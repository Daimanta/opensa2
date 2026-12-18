# Colonisation

How a colony ship colonises a planet in the original, and what opensa2 does.
Addresses are Armada2.exe (1.1). ODF keys are named; their values come from
the install at run time.

## The order

- **Command.** Colonise is AiCommand 38 (0x26). Colony::GetAction (0x4af280)
  turns a right-click on a planet (command 1) or the colonise command into
  action 0x26, or 0x4026 (shown disabled, cursor `c_nocolonize`) when
  Colony::CanStartColonizing says no. The cursors are `c_colonize` and
  `c_nocolonize` in cursor.spr.
- **Who may.** CanStartColonizing (0x4af420), for a ship without a
  cleansing weapon (ColonyClass +0x450 = `cleansingWeaponIndex`, -1 when
  absent), is Planet::IsColonizable(team) (0x4b5b30): the planet's class is
  `isColonizable`, the planet is nobody's or the team's own, and no colony
  ship is working it (Planet +0x2b8, SetColonizer / GetColonizer).
- **Taking the order.** ColonyShipProcess::Handle_New_Command (0x42cae0):
  the captain's voice (topic 0xc), Colony::SetPlanet, timers +0x1b4 and
  +0x1b8 at 2 s and +0x1bc at -1, and the ship's colonist budget
  (Colony +0x254) at Planet::GetPopFromLevel(1), the sparse population
  (`cfgPOP_SPARSE`). Stop (3) and command 0x13 cancel it
  (Colony::CancelColonization, voice topic 5).

## mColonize (0x42ce50)

- **Range.** Colony::GetColonizeRange (0x4af370) reads +0x168 of the
  first weapon's ordnance class: for pods that is ColonizerPodClass's
  `orbitRange` (ctor 0x576090 reads `partySize` to +0x164 and `orbitRange`
  to +0x168), not the launcher's `range`. A ship with a cleansing weapon
  uses 400. While the gap between the
  two spheres is more than range - 30 the ship moves (warp allowed) to a
  point on its side of the planet, range - 100 off the surface.
- **In range.** It stops if the planet is another team's or another ship
  is colonising it. Otherwise it becomes the planet's colonizer (computer
  voice topic 0x39) and circles the planet at range
  (Circle_Static_Target).
- **Borg.** Ships with Borg control (cCraftControl vtable +0x50; the Borg
  colony ship's weapon is the `colonybm` beam with `transferAmount` and
  `transferTime`) hold still and servo with
  cBorgControl::BorgServoDirectionWithPitchOffset (0x4ac480): yaw =
  atan2(d.x, d.z), pitch = offset - atan2(d.y, |d.xz|), with d the
  planet's centre to the ship and offset +pi/2 (-pi/2 while the cleansing
  timer +0x1bc runs after a cleansing shot). They wait until the ship's
  up axis (transform row +0xc) is within cosine 0.98 of d, i.e. the ship
  lies along the planet's normal, then 2 s (+0x1b8), then fire. They
  finish when their special energy is under 100 or the planet is full.
- **Colonising beam** (ColonizingBeam, 0x576aa0..0x576e80). Class
  +0x160 `transferTime`, +0x164 `transferAmount`; the beam keeps
  +0xf4 = transferTime / transferAmount seconds a colonist and +0xf8 =
  colonists left. Simulate (0x576b50): from the weapon's hardpoint to the
  target, shortened to the planet's bounding sphere along the line to its
  centre; it goes at once when its owner's Colony::GetPlanet is no longer
  the target (so ending the order cuts it), else every whole colonist due
  lands (Planet::LandColonists) and comes off the beam and the ship's
  colonists (+0x254); it goes when its `lifeSpan` is over.
- **Pods.** Everyone else fires Colony::FireColonizerPod (0x4af3b0, the
  launcher at its `shotDelay`) until the planet is full: population at its
  most (Planet::GetMaxPopulation 0x4b5550: the class's `maxPopulation`
  level, `sparse` .. `heavy`, as `cfgPOP_*`) or the budget used up. Each
  pod (ColonizerPod::Init 0x5762a0) takes min(budget, `partySize`) off the
  budget; on hitting the planet (ColonizerPod::Hit 0x576750) it calls
  Planet::LandColonists (0x4b57c0): a planet that is nobody's or that
  team's gains them, clamped to its most. Planet shields stop pods.
- **Done** (0x42d3e0). Budget 0. A planet that was not the team's becomes
  it (Planet::SetTeam, computer voice topic 0x3a, DebriefingData::
  SetColonized). A Borg ship hands the planet its crew above the race's
  `crewRedStatus` share and stops. A pod ship gives the planet all its
  crew and lands: it flies into the planet (+0x1b0, Do_Timestep 0x42ccf0)
  shrinking to 2/31 of its size at the surface, where it is removed.

## Pods and the landing in detail

- **Pods.** In the game a pod goes straight from the ship down to the
  planet's surface and lands `partySize` colonists there; it is drawn with
  its `shotGeometry` model and leaves a trail. The ordnance also has
  `orbitRange` (the colony ship's working distance, see Range),
  `stayDuration`, `fallDuration` and `fallRate`; what ColonizerPod::
  Simulate (0x576340) does with the last three is not worked out, and the
  game shows no wait in orbit. With the stock values a colony ship sends
  ten pods of 100 to reach the sparse level.
- **Trail.** The trail is not drawn by ColonizerPod or Missile code: the
  pod's `shotGeometry` model has a type-12 emitter node naming an
  `@emitter` in the sprite tables (ST3D_SpriteTableParser::
  ReadParticleEmitter 0x63d1ce), and its particles stay where they were
  emitted, so the flying pod leaves them behind. Each particle plays its
  sprite node's colour animation over its age. opensa2 emits them at the
  emitter's `firing_period`, moves them at its `velocity` and grows them at
  its `expansion_rate` (mapview drawPods / drawTrailPuff).
- **Landing.** Once done, a pod ship takes no more orders. It keeps
  circling the planet at its drawn scale's share of full speed, on a
  circle 5 x scale units a second tighter (the radius is the distance from
  the planet's centre), shrinking from full size toward 2/31 at the
  surface. From the circle at `orbitRange` (about 120 units off the
  surface plus the ship's radius) that takes roughly a minute.
- **Admiral's Log.** A landed colony ship is neither lost nor recycled:
  its Ships entry ends at Commissioned and the Build tab counts it as not
  lost (a saved log shows this). It does stop counting as one of the
  team's crafts.

## A colonised planet over time

Planet::Simulate (0x4b5220), every frame:

- **Crew.** The planet's team gains crew (Team::AddCrew): its race's
  `crewAccumulationRate` (Race +0x290) x population / `cfgPOP_HEAVY` x 4
  a second.
- **Growth.** A planet with no team, or below `cfgPOP_SPARSE`, does not
  grow. Otherwise the population grows by `crewAccumulationRate` x the
  planet class's `civilianPopulationModifier` (PlanetClass +0x49c, default
  1; Planet +0x2bc) x `cfgPLANET_CIVILIAN_RATE_MODIFIER` x (population /
  most x 4 + 1) x 0.2 a second, clamped to 0 .. the most (the class's
  `maxPopulation` level). So a freshly colonised planet starts slowly and
  speeds up as it fills; a screenshot of the original shows 1024 shortly
  after colonising.
- **Neutral again.** A planet that has a team but no crew left is made
  neutral (Planet::NeutralizePlanet 0x4b5150), with the ColonyLost
  announcement; opensa2 does the same (test "a colony without colonists
  is lost").
- `cfgPLANET_POP_MORPH_RATE` moves a displayed population (+0x2c8)
  toward the real one, for the atmosphere's look; opensa2 tints from the
  population directly.

opensa2: `World.updatePlanets`, `World.civilian_rate`,
`ObjectType.civ_pop_modifier`.

## opensa2

`World.orderColonize`, `canColonize`, `activeColonizer`, `updateColonize`,
`finishColonize`, `updateLanding`, `landColonists`, `landingScale`;
`updatePods`, `Pod`, `orbitAt`, `Log.landed`;
`SpecialKind.colonize` (ColonizerPod and colonybm specials);
`servoToNormal`, `updateColonyBeams`, `ColonyBeam` (the Borg beam);
`World.pop_levels` from RTS_CFG.h. The player orders it by right-clicking a
planet with colony ships selected (cursor `c_colonize` / `c_nocolonize`) or
with the colonise button on the palette. A planet's colonizer claim lapses
when its ship takes any other order. The range is measured flat (planets
often sit above or below the ships' plane). The path grid treats a
planet's square footprint (1.1 x its radius) as impassable and the
working spot lies inside it, so the ship paths to a point outside it and
steers straight in from there; once circling, it only goes back to
approaching if it drifts 100 beyond range. A pod ship finishes only once its
last pods are down, so the planet is at the full sparse level when the
descent starts (the original's check is on the budget alone, but in the
game the planet shows 1000 when the ship goes down). A landing ship leaves the selection
and cannot be picked. Save version 11.

Not yet: the pods' own flight path (ColonizerPod::Simulate is only
summarised above; ours fly straight, wait and drop), the Borg circling while
they aim, the voice lines, the cleansing weapon, planet shields stopping
pods, and a planet's team (ours keep `colonized_by`; the original sets the
planet's team).
