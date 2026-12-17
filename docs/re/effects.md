# Effects

How the game presents combat and damage, and what opensa2 does. Sources:
the game's code (function names from Armada2.pdb), the ODFs and the SOD
node trees of the installed game.

## Shield hits

- `Bullet::Simulate`, `Beam::Simulate` and `Missile::Simulate` call
  `ShieldEffect::CreateShieldHit(target, hit matrix, type, duration, 1)`
  when a hit lands while the target still has shields.
- The type and duration come from the ordnance: `shieldGeometryName`
  (looked up in a table of shield models; default `xshldx01`) and
  `shieldDuration` (default 0.8 s; a few ODFs set 1.0).
- `Craft::ShieldsDown`, `ShieldCollapse` and `CheckDerelict` show
  `xshlddie` (type 1, duration -1) when the shields fail.
- Specials use other entries of the same table: `wshldadd`, `wshldsub`,
  `wcorbrfr`, `wshldrmd`, `wmanhiem`, `WEclairlink1`.

opensa2: the sim reports each hit for the step (`World.hits`: target,
where the shot came from, whether the shields took it, the ordnance's
shield model and duration, and whether the shields collapsed). Mapview
draws the model around the ship, scaled to it and turned towards the
shooter, additively, fading over the duration; a new hit restarts the
flash. The collapse flash lasts 1.5 s (a guess, as the game's -1 means
the model's own length).

## Damage effects

A ship model's `Damage` node has one child per system: `Engines`,
`Life`, `Target` (weapons), `Shield`, `Sensors`, `Crew` and `Borg`, each
holding that system's sparks, smoke and leaks (on the Federation
destroyer: steam under Life, plasma under Engines, crew1-5 markers under
Crew). The game's spark timing is per system (`%sSparkTime` in the
craft ODFs).

opensa2: the effects of each group show while its system is below full
strength; effects directly under `Damage` show below half hull, and
`Crew` ones below half the crew (both guesses). `Borg` ones are not
used yet.

## Billboard effects (transporter sparkle)

AddTransporterEffect(h) calls AddBillboardEffect(h, "ftransport") (the
Federation sprite, whatever the race; races name their own
`transportSprite` in odf/other). GameObject::SetBillboardEffect looks the
sprite node up (database element type 6) and keeps it at +0x3c unless one
is already set; RemoveBillboardEffect clears it. GameObject::RenderInternal
draws it after the model with ST3D_Instance::RenderSpriteNodeEffect,
centred on the object and as wide and high as its bounding radius. It
stays until removed. The ftransport sprite plays the `tex4x4` flipbook:
16 frames in 0.5 s, row by row through a 4×4 grid of sprite-sized cells.

Here: `Entity.billboard` holds the node name; mapview draws it in the
additive pass as a camera-facing quad and steps the sprite's texture
flipbook (`@auto` column, row or square). kling10 puts it on two ships of
its opening cutscene, kling05 on one object at the start.

## Map lighting

- **Lights.** An object whose ODF is `dlight` (GameObjectClass ctor
  0x4ccd9c) gets an ST3D_Directional_Light.
- **Registration.** GameObject_PreRenderAll (0x597f30) registers each light
  every frame (RegisterLight) with the object's transform and its colour
  (GameObject +0x18, when +0x24 is set).
- **In the BZN.** A light's colour is the object's first three values (f32
  r, g, b). It shines along the transform's third row (front axis).
- **Two lights.** Maps usually place two: `directional_light_down`, bright
  (white or light grey), shining down at 45°; and `directional_light_up`, a
  dim tint shining up, which lights the undersides of ships (fed01:
  (0.05, 0.29, 0.53)).
- **Three lights.** A few maps have three: borg05, borg06, fed04, kling06,
  tutorial2 and tutorial_UI.
- **Ambient.** `g_ambient` (default black) is saved in the map header as
  AmbientRed/Green/Blue (SaveGame_MainSave 0x603331): the three floats
  after the header's last one-byte value. Most maps use 0.25 grey; fed01
  uses (0.66, 0.34, 0.34).
- **opensa2.** It reads all of these (`Bzn.ambient`, mapview `mapLight`).
  The model shader takes up to three directional lights.

## Nebulae

- **Model.** A nebula's model (e.g. Mnebula6.sod) has only sprite nodes
  (type 3). Each node's name, minus its `_n` suffix, is a sprite node in
  Sprites/nebula.spr (e.g. `bigradon1`). That entry gives the sprite (a
  tile of Mnebula1..5.tga, near-grey textures), a colour animation
  (yellow, red1..3, purple1, green1, blue1, multi2, in animation.spr), a
  size and a fixed colour.
- **Colour.** ST3D_SpriteNode::RenderInternal (0x63c300) sets the sprite
  colour to `s_diffuseColour` × the node data's colour (+0x20). A colour
  animation channel writes that same field, so a colour animation
  replaces the fixed colour, which is not multiplied in. `s_diffuseColour`
  is white, scaled by the fade-out (NebulaInstance::ComputeFadeOut
  0x4a5680).
- **Blend.** NebulaClass gives every nebula sprite one shared texture
  material, "NebulaTexture" (s_SetTexturesRecursive 0x49dd40). It is
  built with the same arguments as the engine's "additive" material.
- **Glow light.** Nebula::InitializeGeometry (0x4a4430) turns each
  nebula to a random direction. It also adds a point light ("Nebula
  Glow", range 300) in the class's `red_glow`/`green_glow`/`blue_glow`
  colour; Simulate_Nebula_Lights (0x4a5160) pulses it within the
  `*_glow_range`s. That light tints nearby ships.
  - The light is a ST3D_Point_Light with both range fields (+0x100,
    +0x104) at 300. Its colour starts at the class's glow colour
    (NebulaClass +0x22c..+0x234, default 0.5 each).
  - Simulate_Nebula_Lights sets it every frame to glow + sin(+0x220 × t)
    × glow_range, each channel at least 0. +0x220 is
    `speed_change_period_divisor` (default about 0.319); t is the
    instance's clock (+0x190).
  - opensa2 (`collectNebulaLights`, `nebulaGlowAt`) adds the lights
    within 300 to a ship's lighting as one extra directional light. Each
    fades linearly to 0 at the range; the engine's point-light falloff is
    not traced. The shader has a fourth light for it.
- **Size.** ScaleSOD is passed to LoadDatabase, and ReadNode
  (0x63ef30) multiplies only node translations by it. It spreads the
  sprite nodes apart without enlarging them.
- **Billboard extent.** ST3D_Sprite::DrawScaled3D (0x63aa90) builds a
  billboard from position − size to position + size in camera space.
  ST3D_SpriteNodeData::SetSize (0x63c820) halves only non-billboard
  sizes. So a billboard sprite node is twice its written size wide and
  high; a `(400,400) ... billboard` nebula puff is 800 units across.
  AccumulatePoints (0x63c4b0) bounds it the same way.
- **Occlusion.** Nebula::sCullOccludedNebula (0x4a52c0) runs every frame
  from GameObject_PreRenderAll. Each nebula on screen gets an angular
  radius (0.5 × bounding radius / camera distance) and a depth along the
  view direction, and the list is sorted nearest first
  (s_NebulaDistCompare).
  - For each nebula, every nearer one whose disc overlaps it lowers its
    visibility: v *= 1 − fade(near) × 0.33 × o.
  - o = min(((r_a + r_b − separation) × 0.5 / r_a)², 1), scaled by
    depth difference / (0.25 × near radius) when that is smaller.
  - v < 0.61: the nebula is not drawn (hidden flag +0x1b0).
  - Otherwise fade (+0x1d0) = (v − 0.61) / 0.15 when v < 0.76, else 1.
  - Render puts the fade into the instance's diffuse (+0x98), which
    becomes s_diffuseColour for its sprites.
  Without this, the additive sprites of a few hundred nebulae seen
  end-on add up to white.
- **opensa2.** The billboard shader takes the animation colour in place
  of the vertex colour when the batch's animation is a colour animation.
  mapview draws each nebula's sprites as one billboard group, which
  `cullNebulae` fades like the game does. The bounding radius is
  approximated from the sprites' extent.

## Planets (Planet_Database 0x595670, GroundMesh 0x595ba0)

- **Model.** Planet::InitializeGeometry (0x4b4e20) builds a
  Planet_Database(radius = the SOD's bounding radius, groundDistance,
  speed) and makes it the visible database, so the SOD itself is never
  drawn.
- **Meshes.** Each GroundMesh(radius, first quarter, quarters) is a
  sphere of latitude/longitude bands, which is why planets look round:
  - ground: `GeoSphere01` (quarters 0–1) and `GeoSphere02` (quarters
    2–3) at radius − groundDistance, each wrapping one texture
    (`<groundTextureName>1` / `2`) from pole to pole;
  - atmosphere: `Atmosphere` (0, 4) at radius, with the "atmosphere"
    material and `atmosphereTextureName`.
- **groundDistance.** > 0 gives ground and atmosphere; −1 … 0 the
  ground only; < −1 the atmosphere only (class J, −100).
- **PlanetClass defaults.** groundDistance 3, relativeAtmosphereSpeed
  0.55, turbulence 1, ground "PB_CLSSM", atmosphere "PA_ECFR0" (alpha
  cloud texture).
- **Band size.** RenderInternal (0x595910) recomputes the meshes each
  frame with band angle 2·acos(1 − 0.0015625·√(d² + r²)/r), clamped to
  π/64 … π/4 (d is the camera distance).
- **UVs (GroundMesh::mSetUVs 0x595f30).** Each quarter of longitude
  is its own grid. v = θ/π from the north pole. u = (4/quarters) ×
  (f·φ/2π + (1 − f)·(2q + 1)/8). sInitAngleTables (0x595d60) sets f:
  θ/45° within 45° of the north pole, (180° − θ)/45° within 45° of the
  south pole, and 1 in between (the cap angle is 0x773a50, π·45/180).
  So only near the poles does u close in on the quarter's centre; the
  quarters meet without a seam around the equator.
- **Spin.** Planet::mSetRotationRate (0x4b4cf0): rate = rotationSpeed
  (default 0.07 rad/s) × (1 + 0.4r), negated one time in ten. Simulate
  turns the planet by rate·dt about its y axis, and PlanetInstance
  keeps the accumulated angle and time.
- **Atmosphere turn.** SetAtmosphereParameters(time, angle) (0x595ab0)
  sets the atmosphere node to yaw(−angle × speed), speed =
  relativeAtmosphereSpeed × (1 + 0.4r) from InitializeGeometry. It also
  hands the time to the turbulence.
- **Turbulence (mAddTurbulence 0x5960e0).** When turbulence > 0, the
  atmosphere's UVs move every frame: u += 0.01·sin(3θ + 7φ + t) and
  v += 0.01·sin(1.5θ + 5φ + 0.6t).
- **Atmosphere tint.** SetAtmosphereTint (0x595b10) sets the
  atmosphere's lighting material: ambient = tint × 0.5, diffuse =
  tint × 0.75. PlanetInstance::mSetupAtmosphere (0x4b6b40) calls it on
  every planet with an atmosphere.
  - With no race (+0xb0), the tint is white.
  - Otherwise it is white × (1 − f) + race tint × f. The race tint is
    the race ODF's `atmosphereTint` (Race +0x464).
  - f = civilian population (+0xac) / Planet::GetPopFromLevel(the
    class's level). The level comes from the ODF's `maxPopulation` word
    (s_populationLevels: Unpopulated, Sparse, Light, Medium, Heavy; the
    pops are RTS_CFG.h's cfgPOP_*).
- **opensa2.** `model.planet` builds the same layout and UVs at π/64,
  with the atmosphere alpha-blended over the ground. mapview spins
  planets and their atmospheres; the random factors are fixed per
  planet. The model vertex shader applies the turbulence. The atmosphere
  material and tint follow the game.
  - The race is the script's SetRace, else the colonists'.
  - The population is the script's SetPlanetCivPop, else the
    colonists'.

## Chunks (ST3D_ChunkManager)

Craft::Explode (0x4c6ab0), BuildingEffect::SafeDestroyConstruction and
the Species 8472 cocoon (Evolver 0x4b0770-0x4b0970) call
ST3D_Instance::Fragment (0x62eb20): the model breaks into flying pieces.

- **Settings.** ART_CFG.h: ST3D_CHUNK_MANAGER_MAX_CHUNKS,
  ST3D_CHUNK_SIZE_FACTOR, ST3D_CHUNK_LIFETIME_AVG,
  ST3D_CHUNK_LIFETIME_DEVIATION, ST3D_CHUNK_MAX_ANGULAR_VELOCITY,
  ST3D_CHUNK_MAX_VELOCITY (compiled defaults 3000, 0.6, 3, 1, 4, 200).
  ST3D_CHUNK_REFINEMENT_FACTOR (0.7) only matters with the console
  variable `chunk_refine_mesh` (off), which splits large faces first.
- **Meshes.** FragmentRecursive (0x61ae20) walks the model's nodes and
  runs CreateChunks (0x61b7c0) on each mesh; the chunk size is
  SIZE_FACTOR × the mesh's bounding radius.
- **Grouping.** SelectFaces (0x61b5b0) takes a random remaining face
  and then every remaining face with a corner closer than the chunk size
  to that face's first corner, until no face is left. Past MAX_CHUNKS the
  oldest chunk goes.
- **A chunk (0x61bcd0).** Centred on the mean of its vertices; lifetime
  AVG + DEVIATION × U(−1, 1); a direction uniform on the sphere and a
  speed U(0, MAX_VELOCITY), the maximum × √(r / 100) for a mesh radius r
  over 100; spin U(−1, 1) × MAX_ANGULAR_VELOCITY per axis, the maximum ×
  100 / size for chunks larger than 100. RandomSequence::GetFloat()
  is U(−1, 1), GetFloat(m) U(0, m).
- **Running.** SimulateAll (0x61acc0) turns each chunk (Spinner), moves
  it and removes it when its lifetime is out: no fading. Chunks are lit
  as the model, with the object's colour (GameObject::GetColor).
- **Particles.** Explosions (not cocoons) pass a flag. At the highest
  detail (0x61ba18), a chunk has a 2% chance to ask for a particle
  emitter: one of "chunk1".."chunk3" at random, from the "chunk"
  sprite group (CreateParticleEmitterInstance).
  - emitter.spr defines none of these; its only chunk emitter is named
    `chunk1_disabled`, so no chunk ever gets one.
  - odf/other/chunk.odf's `[ChunkEffect]` smoke settings are not read
    by the executable either.

  Chunks fly without trails, in opensa2 as in the original.
- opensa2 builds one index buffer per break-up from the model's faces,
  grouped by chunk, and draws each chunk with the model's vertex buffer;
  glow (additive) parts do not break up.

## Asteroid fields (AsteroidField 0x49ffe0-0x4a2380)

An asteroid field (`classLabel = "asteroidfield"`, e.g. mafield.odf) is
a handful of rock models moving about the field's centre. It is only a
picture: Simulate (0x4a1980) runs it while the field is visible, and
the field's obstacle (Setup_Asteroid_Footprints) does not move.
Move_Field_Along_Belt is empty.

- **Class (0x49c830).** ODF keys `minAsteroids`, `maxAsteroids`,
  `fieldRadius`, `orbitingSpeed`, `repelIfWithin` (a fraction of
  fieldRadius) and `rotationSpeed`. The rock models are the table at
  0x6b07e8: master, master1..master5, master4 again, master7. They are
  loaded at the class's scale (`scaleSOD`), and their sprite nodes are
  hidden.
- **Placing (InitializeGeometry 0x49ffe0).**
  - Count: min + U[0, max − min].
  - Each rock: a random model, at (R − s)·(U, U/2, U) in a random turn.
    s is the largest rock so far (bounding sphere |centre| + radius),
    and U is U(−1, 1).
  - The rocks' centre of mass is moved to the field's centre, and each
    rock kept to |p|² ≤ L − 1, where L = (R − s_max)².
  - Velocity: a random direction with |dir · p̂| < 0.2 (any direction
    for a single rock), times 2·orbitingSpeed. The net momentum is then
    taken out.
  - Spin per axis: (U/2 + 0.4, U/2 + 0.2, U/2 + 0.7)·rotationSpeed rad/s.
  - The total energy E₀ is kept.
- **Forces (Force 0x4a0cb0, Potential 0x4a0de0).** With a =
  repelIfWithin·R and v = orbitingSpeed, a pair pushes apart along the
  line between them with f = (a/r² − 1/a)·mᵢmⱼ·v². That repels within a
  and attracts beyond it; the potential is (a/r + r/a)·mᵢmⱼ·v². All
  masses are 1. ExternalForce (a wall −100·p / (L − |p|²)) exists, but
  the step does not use it.
- **Step (InternalSimulate 0x4a1630).**
  1. Pair accelerations.
  2. v += a·dt/2, p += v·dt, v += a·dt/2.
  3. The model turns by spin·dt about its own axes.
- **EnforceConservation (0x4a13e0).**
  1. Recentre and keep each rock within the room.
  2. If the total energy moved more than 2% from E₀, take it as the new
     E₀ (the game logs a warning).
  3. Otherwise scale every velocity by √((E₀ − pot)/(E − pot)) when that
     is defined and the kinetic energy is above 1e-4.
- **opensa2.** Mapview runs the same model per field, seeded by the
  object's label so a map looks the same each time. It runs only while
  the field is shown to the player and the game is not paused, with
  steps of at most 0.1 s. Bounding spheres come from the model's box
  (centre and half diagonal).

## Model animation by event (ST3D_Instance)

- An instance's channels play by its flags (ST3D_Instance +0xc,
  Entity::SetAnimationFlags 0x4cfe70): bit 1 loops; without it the
  channel plays once and then holds its last key, or with bit 4 plays
  backward once and holds the first key (ST3D_AnimationChannel::Evaluate
  0x613910). Time runs from TriggerAnimation (0x62ea90, instance +0x18);
  with the animation off (+0x76, EnableAnimation) the first key shows
  (Animate 0x62eab0, ForceFirstAnimationFrame).
- GameObject::InitializeGeometry: the class's `animation` (GameObjectClass
  +0x98): 1 once (flags 2), 2 looping (flags 1), otherwise off.
- Events:
  - ConstructionRig::StartBuild (0x4afc90): once forward;
    WorkerBeeHasReturned (0x4b0170): backward.
  - Shipyard::Simulate (0x4bb6e0), with `buildAnimation` (+0x49c):
    Producer::IsBusy -> backward, else with its output queue empty ->
    forward; only when the flags change.
  - Shipyard::SetRepairDock (0x4bb8a0), with `repairAnimation` (+0x49d):
    a ship docks -> forward, released -> backward.
  - ResourceTransferInterface::SetDock (0x4d6f20): a freighter docks ->
    looping; undocking turns the animation off.
  - Not yet: Weapon::Simulate (once forward on the owner when it fires),
    FireballExplosion, WormholeGenerator open/close.

## Selection effect and object tooltips

- **Selection** (SelectionEffect, ctor 0x599a70, Render 0x599e80,
  Simulate 0x599e20): the `select` model (sm_SodFilename), fitted to
  1.2 x the object's shield ellipsoid (each axis at least 15) over the
  model's radius, drawn in a flat colour. Craft: by their team's relation
  to the player (Team::SetRelation: 0 enemy (0.7, 0, 1), 1 neutral
  (0, 0.7, 1), 2 ally, own included, 0.6 grey) times
  0.25 + 0.2 sin(phase)(1 - h); the phase runs at
  2 pi ((1 - h) 2 + h 0.2) per second (h: entity +0x158, taken to be the
  health fraction), so damaged craft pulse. Other objects: their team
  colour x 0.25. Both times the selection opacity (profile +0x48).
  Effect flag 2 blinks (on for half of 500 or 506 ms); the hover flag 4
  alone draws black, so only selected objects show it
  (SelectionDisplay::PreRender 0x508e9e). opensa2 leaves out the blink. In play the oval also has a thick edge in
  the team colour; no separate draw for it was found in SelectionEffect
  (one GeoSphere mesh, the `selection` lighting material: diffuse set
  per frame at +0x24). opensa2 draws it as a band along the shell's
  outline (mapview drawSelectionRim).
- **Tooltips** (DisplayInterface::TooltipOn, SelectionDisplay::GetTooltip
  0x5098f0 / GetVerboseTooltip 0x509a00): the object under the mouse,
  nebulae included (Nebula::IgnoreTooltipInterface is false). Short: a
  named craft's "<name> <GUI_CP_CLASS_SEPARATE> <class name>", anything
  else its ODF `tooltip` string (its name without one). Verbose: the
  same, then GUI_CP_TOOLTIP_SEPARATE and the ODF `verboseTooltip` on the
  next line. They follow the Help button's tooltip states
  (comm-panel.md). opensa2: mapview drawSelection, drawObjectTooltip.

## Shield ellipsoid (GameObjectClass::InitShieldMatrices 0x4cda70)

Each class's shield is an ellipsoid centred on the model's bounding box,
its semi-axes sqrt 3 x half the box on each axis (through the box's
corners), kept as object-to-shield (+0x8) and shield-to-object (+0x38)
matrices (GetObjectToShieldTransform / GetShieldToObjectTransform);
mGetMaxShieldRadiusSquared (0x4cdcb0) widens it if a node lies outside.
Shield hits and the selection effect are fitted to it. opensa2: mapview
shieldFrame (GpuModel.half_extent), used by drawShieldFx and
drawSelection; the node check is left out.

## Info bar colours (TextAndSprite::GetCurrentColor 0x4ec5d0)

Each icon and its number share one colour from the item's percent
healthy (+0x108, set by UpdatePercentHealthy of HullText, ShieldText,
CrewNumText and EnergyText): green (ST3D_Colour_Green) above the race's
crewYellowStatus (+0x288) x 100, yellow above its crewRedStatus
(+0x28c) x 100, else red. opensa2: mapview drawInfoBar.

## Shield hit flashes (ShieldEffect / ShieldHit)

- The default shield model (ShieldEffect::GetDefaultSOD) is a cap on the
  -z side of its sphere; it is fitted to the shield ellipsoid with the
  cap turned towards the shot.
- ShieldHit::ShieldHit (0x473ca0) keeps Craft::GetShields at +0xc0 (-1
  for non-craft); DrawShield (0x474070) colours the lighting material
  white when it is below 0, else (1 - shields, shields, 0): green at full
  shields, red when they are nearly gone.
- opensa2: mapview collectShieldHits / drawShieldFx (ShieldFx.strength).

## Fireball size (FireballExplosion)

Explosion::Init(matrix, radius) (0x464850) only sets the explosion's
bounding sphere to the dying object's radius; FireballExplosion::Submit
(0x4656d0) draws the fireball model at its own size at the object's
place, turned slowly about a random axis (Init 0x465470,
Build_Axis_Rotation_Matrix 0.01). Each class names a fireball sized for
it. opensa2 draws it unscaled (drawExplosion), turning about an axis of
its own at 0.3 rad/s (0.01 a frame taken at 30 frames a second).

Shockwave (FireballExplosion::Simulate 0x465510; ShockwaveExplosion
0x466f20..0x4676c0, class keys from 0x4679b0): after `shockwaveDelay`,
only when the object's radius is above the fireball's `shockwaveMinimum`
(class +0x5c), the `shockwave` explosion is built. Its largest radius is
the object's radius x `radiusFactor` (+0xdc, Init 0x466fd0); it grows
with its scale (Simulate), is a flat textured ring mesh of `rays`
segments in `color` (`texture`), fades (`fadeFactor`), and damages craft
it passes (damageBase, damageVariance, damageThreshold,
shieldCrewModifier, hullCrewModifier). opensa2 draws a flat band in
`color`, growing at `rate` up to that radius and fading as it grows; the
texture, the rays, fadeFactor and the damage are not done yet.
