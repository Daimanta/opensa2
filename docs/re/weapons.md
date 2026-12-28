# Weapons: range and artillery

## Range is measured between hulls

- **Firing.** Weapon::mAbleToHit (0x66f8c0) lets a weapon hit a target
  when the distance from the firing point to the target is within the
  weapon's `range` (Weapon::Range, class +0x1c0) plus the target's
  bounding radius plus the shooter's. In effect the range runs from hull
  to hull, so a big target is reached sooner and a big shooter
  (starbase) reaches further.
- **Closing in.** CraftProcess::GetWeaponRange (0x438e40) gives the
  craft's range: a commanded special weapon's, else the weapon set's
  longest ordinary range (Carrier::mUpdateInformation +0x20; special
  weapons not counted). CraftProcess::ShouldWeMoveCloserToTarget
  (0x438a80) moves in while the target range is more than that range
  less max(0.2 x range + 5, sk_ATTACK_BUFFER 50). The target range is
  set at 0x43a98d to the centre distance less both bounding radii; a
  planet target adds its radius again.

So a Steamrunner (artillery range 1200, radius about 12) attacking a
Federation starbase (pulses 900, radius about 122) holds 955 off the
base's hull, about 1089 from its centre. The base reaches 900 + 122 + 12
= 1034, so the Steamrunner outranges it.

opensa2: `World.fireWeapons` and `tooFar` (chase and pursuit, direct
attack mode; the attack patterns keep their 1.1 x range on the hull gap).
The sim measures on the ground plane, the original in 3D.

## The target must be seen

CraftProcess::Valid_Target (0x43a2f0) refuses a craft whose visible-to
mask (GameObject +0x8) has no bit of the ship's team
(GetTeamsVisibleTo 0x4d0d00: allies count). So no ship picks a target
its team does not see, however far its weapon reaches. An ordered
target out of sight is kept and approached, but
CraftProcess::ChooseAValidTarget (0x43a8f2) fires at it only for an
AI-controlled ship; a player's ship takes the nearest valid enemy in
range meanwhile.

The Steamrunner (`rangeScan` 900, torpedo 1200, phaser 500) therefore
needs a spotter for the last part of its range (SiegeFleet::
SpotTheTarget 0x448c20 sends one for the computer players). With its
sensors out a craft sees `damagedScan` (125; CraftClass 0x4c0c40).

opensa2: `World.teamSees`, `mayFireAt`, `scanRange`.

## Artillery (ArtilleryClass, Artillery, ShockwaveExplosion)

Artillery torpedoes (for example `artlphot`: `targetLocation = 1`,
`needTarget = 1`, range 1200) use an ordnance with
`classLabel = "artillery"` (ArtilleryClass 0x572e70):
- **Ordnance keys.** `objectName` is the explosion and `blastRadius` its
  size. The ordnance has no damage of its own.
- **Flight and landing.** The shell flies to the point aimed at. On
  arrival, Artillery::Hit (0x573280) builds the explosion there with the
  blast radius as its size; the shooter is blamed for the damage.

The stock explosion (`xartil`) is a `shockwavexplode`
(ShockwaveExplosionClass 0x4679b0):
- **Keys.** `rays`, `color`, `damageBase`, `damageVariance`,
  `damageThreshold`, `shieldCrewModifier`, `hullCrewModifier`,
  `texture`, `radiusFactor`, `fadeFactor` and `rate`.
- **Damage** (ShockwaveExplosion::Simulate 0x467340). The ring's radius
  is 2 x rate x age. Every frame each craft within it (alive, not
  derelict; friend or foe) is hit by registerTargetHit and takes
  (damage + random x variance) x (1 - distance / radius) x frame time,
  with the threshold and crew modifiers.
- **End.** It ends once the radius passes blast radius x radiusFactor
  (AdjustLighting 0x467610). With rate 60 and blast radius 150 that is
  1.25 s.

Before this, opensa2 dropped artillery weapons: their ordnance has no
`damageBase`, so ships like the Steamrunner fought with their phasers
only. Not done yet:

## Will a shot hit (Weapon::mWillShotHit 0x66fb30)

- **Always.** A target that is not a craft, or a craft that cannot move
  (its process +0x30 off, or +0x1bf set), is always hit. opensa2: the
  target cannot move (stations, held, engines out, no crew).
- **The chance.** `hitChance` is a cLookup (WeaponClass +0x1c4, read by
  ParameterDB::Get 0x535630): a default (`%g`), then pairs of a quoted
  class name and its value, e.g. `0.8 "fscout" 0.3`. cLookup::Find with
  the target class's id gives the value for that class, else the
  default. No stock ODF uses pairs. The ordnance's `damageBase` is a
  lookup too (Ordnance::PrecomputeDamage), read the same way.
- **Movement.** With f the shooter's speed over its top speed (at most
  1, 0 when it is not moving): + f x `impulseToHitModifier` + (1 - f) x
  `stopToHitModifier`. The same for the target with
  `toHitImpulseModifier` and `toHitStopModifier`. Before this opensa2
  had the two pairs the other way round and used all or nothing.
- **Sensor scrambler.** A TimedSensorScrambler on the target subtracts
  its value (not in opensa2).
- **Roll.** It hits when a random number in [0, 1) is below the chance.
  Nothing clamps it.

## The shell's flight (Artillery::Simulate 0x5730f0)

- **Flight.** The shell flies straight along its heading at the
  ordnance's `shotSpeed` (class +0x20). It has no acceleration or
  turning: Artillery::Simulate does not read `shotAccel` or `omegaTurn`.
- **Landing.** When the point it was fired at (+0x68) is within this
  frame's step, it lands there. It creates its `objectName` explosion
  with the class's `blastRadius`, carrying the owner's team, and
  expires.
- **Expiry.** Its life (+0xac) runs down first. At zero it only expires
  (Entity::DoExpire), with no explosion. Artillery::Hit (0x573280) would
  explode it where it is, but nothing calls it. opensa2 used to explode
  expiring shells; it no longer does.

## The shockwave's look (ShockwaveExplosion 0x467020-0x467730)

- **Mesh** (ConstructGeometry). For each of `rays` directions there are
  six vertices at `rate` x 1 and x 2 along the ray. One pair is flat;
  the other two pairs are raised and lowered by 2 units, crosswise. Quads
  join each ray to the next, giving three bands. The texture's v runs 0
  at the inner edge to 1 at the outer; u alternates 0 and 1 from ray to
  ray.
- **Size** (Simulate). The mesh is scaled by the age on x and z (not on
  y), so the band runs from rate x age to 2 x rate x age, the damage
  radius.
- **Draw** (Submit). It is drawn only from an age of 0.01 s.
- **Colour** (AdjustLighting). The material ("shockwave") takes `color`
  (three floats, 0-1). Once the radius passes `fadeFactor` x the end
  radius (the blast radius x `radiusFactor`), the colour is multiplied
  every frame by (end - radius) / ((1 - fadeFactor) x end). At the end
  it turns black and expires.
- **opensa2.** It draws the flat band, additive, with that fraction as a
  plain (not compounding) fade.

## Firing (combat pass, December 2026)

- **One shot per firing.** Cannon::mFire and Launcher::mFire make one
  ordnance from the weapon's best hardpoint (Weapon::mBestOwnerHardpoint)
  each time the weapon fires. Each `weaponN` entry is its own Weapon.
- **Shot delay** (WeaponClass::GetShotDelay 0x665740). `shotDelay` x
  the team's factor (Team +0x214) x (1 + random x 0.05).
  mResetShotTimer adds the crew-status factor (with
  `crewAffectsWeaponDelay`), and TimedHyper's fire modifier applies too.
- **Bursts** (CannonClass 0x660930). `saveFire`, `maxShots` and
  `minimumShotInterval` (defaults: off, 1, 0.5 s) let a cannon store up
  to maxShots shots and fire them minimumShotInterval apart. The only
  stock use (Pulse/pulse.odf) is commented out, so no stock weapon
  bursts.
- **Fire arc** (Weapon::mCheckForwardFireArc 0x66f6c0). The 3D angle
  between the ship's forward axis and the direction to the target
  (acos of the normalised dot product) must be below `fireArc`.
- **Damage** (Ordnance::PrecomputeDamage 0x58f2d0). damageBase +
  random x damageVariance, so never below the base. opensa2 had ± the
  variance.
- **Beams** (Beam::Simulate 0x58b850). A phaser hits once, when the
  beam reaches the target, and stays visible for its lifeSpan (1.6 s
  for the stock phaser).

## Damage (Craft::DamageAlloc 0x4c5bb0)

STDamage: +0 amount, +4 location, +8 damageThreshold, +0xc
shieldCrewModifier, +0x10 hullCrewModifier, +0x14 flags (0x1 ignores
shields, 0x80 no system or hull damage).

1. **Difficulty.** In single player the user's crafts take EASY_DAMAGE
   or HARD_DAMAGE times the hit (RTS_CFG.h); then
   GameSetup::GetDamageModifier.
2. **Split.** The shields take amount x absorption (Craft +0x1d0,
   CraftClass::GetShieldAbsorption 0x4c0d30: 1 - (1 - shieldProtection)
   / Team +0x208). `shieldProtection` (GameObjectClass +0x400) defaults
   to RTS_CFG.h's SHIELD_DAMAGE_PROTECTION. The rest goes on even while
   the shields are up.
3. **Crew through shields** ("Shield Threshold Exceeded"). Only with
   shields up, absorption below 1, damageThreshold above 0 and the
   shields' part above the threshold. excess = part - threshold; crew
   lost = shieldCrewModifier x crew x excess x 0.01 + min(excess, 1),
   or with `saneCrewLossMethod` (CraftClass +0x1f7) and more than 100
   crew shieldCrewModifier x excess x 0.99999 + min(excess, 1); never
   more than excess. Crew is the current crew (+0x1dc), not the class
   crew.
4. **Shields** -= their part; a negative result adds to the rest.
5. **Location** (DetermineHitLocation 0x4c5820). A random whole number
   below 100 against engines, life support, weapons, shield generator,
   sensors and crew in turn; the rest is the hull.
   - The chances (DistributeSystemHitPercentage 0x4c8490): each
     `<part>HitPercent` (hull default 100, crew default 0) for the parts
     still there (a destroyed or missing system gets 0), scaled to add
     up to 100.
   - Facing (DetermineSystemHitProbability 0x4c54f0): with a shooter,
     each `<part>TargetHardpoints` hardpoint (crew:
     `criticalTargetHardpoints`, hull: `hullTargetHardpoints`) weighs
     1 / (cfgFACING_CONSTANT + its distance to the shooter - the nearest
     one's). Chance = (1 - cfgFACING_WEIGHT) x chance + cfgFACING_WEIGHT
     x share x 100, then mRedistributeDamage (0x4c5270) shares what
     fell on missing systems (and on the crew when there is none)
     equally among the systems left, the crew and the hull.
6. **What the hit does.**
   - System (mDamageSystem 0x4c88f0): its hit points drop; when they
     reach 0 the system is destroyed, the overflow goes to the hull and
     `<system>CrewLoss` percent of the crew plus one die.
   - Crew: hullCrewModifier x crew x amount x 0.01 + min(amount, 1).
   - Hull (DamageHull 0x4c8a80): hull points only. No crew dies.
7. **Shields Down.** Whenever the shields end at 0 or below they are
   set to 0 and shieldDelay (CraftClass +0x1ec) starts again. Shields
   above 0 keep recharging at shieldRate under fire (0x4c75a0).

The executable's defaults when RTS_CFG.h lacks them:
SHIELD_DAMAGE_PROTECTION 0.8, cfgFACING_CONSTANT 2, cfgFACING_WEIGHT 0.8.
opensa2 has no team shield upgrades yet (Team +0x208 = 1).

## Systems (CraftSystem, Craft +0x1e0, 0x30 bytes each)

Order: shield generator, engines, weapons, life support, sensors.
+0 working (byte), +1 switched off (byte), +4 hit points (int), +8
`HitPercent`, +0xc adjusted hit percent, +0x10 `CrewLoss`, +0x14
`RepairTime`, +0x18 current hit points (double), +0x20 `SparkTime`,
+0x24 spark timer, +0x28 disable time left, +0x2c
`TargetHardpoints`.

- **Two working states.** A system works at any health above 0; only
  reaching 0 takes it down (mDamageSystem 0x4c88f0). Damaged systems
  that still work repair too (RepairSystem 0x4c8fe0, at
  repairTime x crew status / TimedHyper per point, with repair sparks
  every SparkTime).
- **Back up** (mRenableSystem 0x4c8ad0) only at full hit points, with no
  disable time left and not switched off.
- **Display** (SystemText::GetCurrentColor 0x4ec870): green while it
  works, red while it is down and more than 1% but not all of it is
  missing, grey (0.2) when it is down undamaged (disable timer, switched
  off), on a derelict craft (+0x1bf) and for a missing system. The
  number is the health in percent (UpdatePercentHealthy 0x4ec800).

## Ordnance looks

- **Torpedoes** (PhotonTorpedo::Submit 0x57f100): the `Sprite` drawn
  camera-facing with ST3D_Sprite::DrawScaled3D, `Radius` each way from
  the centre, its flipbook played every `spriteDuration`.
- **Pulse phasers** (PulsePhaser::Submit 0x581cb0): the sprite as a strip
  (RenderAsPolygon 0x63a810: camera-facing, `Radius` wide) `Length`
  long behind the head, shorter while it is still near the muzzle.
- **Phasers** (Phaser::Submit 0x57edc0): the same strip from the muzzle
  to the end of the beam.
- **Muzzle**: the weapon's hardpoint nearest the target
  (Weapon::mBestOwnerHardpoint 0x66fd40).
- **Hits** (Craft::DamageAlloc): damage that gets past the shields sets
  off one of SYSTEM_EXPLOSION_SPRITE_ARRAY (systemexpl1..7) where it
  lands, SYSTEM_EXPLOSION_SIZE_FACTOR (0.14) x the bounding radius, at
  least SYSTEM_EXPLOSION_MINIMUM_SIZE (4). NodeParticleEffect: lives a
  second, at most 4 on an object and 200 in all.

## Craft death

1. **InitialExplode** (0x4c68e0): faster than DRIFTING_THRESHOLD (1) it
   drifts on for DRIFTING_DEATH_SEQUENCE_DURATION (5 s); a hero
   (`isHero`) lasts HERO_DEATH_SEQUENCE_DURATION (5 s), anything else
   STATIONARY_DEATH_SEQUENCE_DURATION (3 s). Swallowed by a black hole:
   none.
2. **DramaticDeathSequence** (0x4c69e0): every
   TIME_BETWEEN_EXPLOSION_SPARKS (0.05 s) a systemexpl sprite at a random
   vertex of the model (the per-object limit of 4 thins them out). Each
   hit on the dying craft takes 0.5 s off (Craft::DestroyShip 0x4c96f0).
3. **Explode** (0x4c6ab0): the `fireball` explosion (default xfirebal)
   scaled to the bounding radius, or after a self destruct the
   `selfDestruct` one (default xselfbal); the model breaks into chunks
   that also get the craft's velocity x EXPLODE_CHUNK_FACTOR (1) or
   SELF_DESTRUCT_CHUNK_FACTOR (2.5).

## Keeping a target (CraftProcess::Update_Who_To_Fire_At 0x43abe0)

- A ship keeps its current target while it is a valid target and the
  distance between the hulls (centre distance less both bounding radii)
  is within its targeting range (combat situation data +0x1c);
  otherwise it takes the candidate the situation data holds (+0x50).
  A cloaked ship with a cloak timer (+0x240 > 0) picks none.
- opensa2 measures both keeping and choosing targets between the hulls,
  as firing already did (Weapon::mAbleToHit).

## Choosing a target (CombatSituation::Assess 0x42dbc0)

- Every 2 s (0x6ae8e8), or when a stored craft has died, a craft looks at
  all crafts within the larger of its scan range and its weapon range.
  The candidate (+0x50) is the enemy with the highest
  **`attackPower` / shields left** (craft +0x1c8; shields under 1 count
  as 1; 0x42e1e4). Distance and hull do not count; of equal ones the
  first found wins. Unarmed crafts (`attackPower` 0) come last.
- **Red alert** (0), attacking without an ordered target:
  ChooseAValidTarget (0x43a859) takes the candidate each time, so ships
  switch, for example to one whose shields have just failed.
- **Everything else** (yellow alert, moving, guarding, hunting, stations)
  keeps its target while it is valid and in weapon range
  (Update_Who_To_Fire_At 0x43abe0).
- **Yellow alert** (1): Fire_At_Regular (0x43af94) fires at a target that
  was not ordered only when the craft was hit in the last 15 s.
- **Going to help** (CraftProcess::Stop): on red alert an idle craft
  without a target attacks who hit it in the last second (0x434488); on
  yellow and red also who hit it or a friend within its scanner range
  (AlliesEngagedInCombat 0x433fe0). Both are attack orders.
- opensa2: `targetScore`, `bestTarget`, `chooseTarget`, `provoker` in
  combat.zig. Differences: ties go to the nearest; a craft that cannot or
  may not go after a target chooses within weapon range only (the
  original can pick one out of reach and then holds its fire).

## Attacking from under cloak

- A fully cloaked craft does not fire (Craft::FireAtRegular 0x4c3262)
  unless a cloak enhancer reaches it (+0x240 > 0).
- **Ordered to attack** it closes in cloaked and decloaks once it is in
  weapon range and has a valid target (CraftProcess::Attack 0x437c7d to
  0x437cb5). An order to use a special weapon (command +0x40) does not
  decloak it there.
- **Idle** it ignores enemies, unless it was hit in the last second
  (CraftProcess::Stop 0x43454b); then it decloaks and attacks. Not on
  green alert.
- **Guarding** it decloaks when its ward was hit in the last second
  (CraftProcess::Guard 0x432be3).
- Moving or patrolling it stays cloaked and does not fire.
- opensa2: `updateTarget` / `leavesCloak` in combat.zig.

## Closing in (CraftProcess::Attack 0x437b50)

- ShouldWeMoveCloserToTarget (0x438a80): not for a ship in a Borg
  fusing or biopulse fleet (AIFleet::IsFusingFleet / IsBiopulseFleet,
  vtable +0x28 / +0x2c). The buffer is max(0.2 x range + 5, sk_ATTACK_BUFFER = 50)
  plus the target's radius; the ship moves closer while the target is
  further than the range less the buffer (out of range, or in range but
  near its edge), or a planet blocks the way. A fleet leader also waits
  while any of its fleet is out of range (AIFleet::IsAnyoneOutOfRange).
- MoveToTarget (0x438db0) heads for the attack location set by
  ChooseAValidTarget (0x43a4f0): from the target's centre towards the
  ship, both bounding radii plus sk_ATTACK_BUFFER out.
- In range, PerformManeuvers (0x438ef0) calls Dogfight (0x439420) by the
  ship's pattern (CraftProcess +0x140; 0 means 6): 6 Stand_Still_And_Shoot
  (0x439920), 5 slows to COMBAT_SLOWDOWN x its speed, 10
  CircleStaticDogfight, the others the flyby (Flyby_Static_Target).
- CircleStaticDogfight (0x4396c0): radius = the smaller of a range of
  the ship's (Craft +0x128 -> +0x28; taken as its weapon range) and
  cfgDOGFIGHT_RADIUS_MODIFIER (exe default 10) x the target's radius; at
  least 200 (when +0x34 is set); then Circle_Static_Target (0x439de0),
  kept on the map and within the combat height bounds.
- CloverleafDogfight (0x4397a0): with rt = the target's radius x 1.42,
  lobe = the smaller of that range and cfgCLOVERLEAF_RADIUS_MODIFIER (exe
  default 1.1) x rt; if 2 x lobe + rt exceeds the scan range, lobe =
  (scan - rt) / 2; at least 50; Clover_Leaf_Attack_Pattern (0x439ba0)
  with lobe and (lobe + rt) x 0.704.
- DOGFIGHT_RANGE (exe 300) and COMBAT_SLOWDOWN (exe 0.5) are also read
  from RTS_CFG.h.
- Circle_Static_Target (0x439de0): the point on the circle
  ANCHOR_PURSUIT_POINT_ANGLE (RTS_CFG.h; exe default pi/4) round from the
  ship's bearing, at the centre's height, kept on the map; the ship is
  pushed towards it by ANCHOR_PURSUIT_FORCE within the combat height
  bounds.
- Clover_Leaf_Attack_Pattern (0x439ba0): near the map's edge
  (IsCloverLeafTooNearEdge) it circles the target instead; otherwise it
  circles one of four lobe centres, the target +- d along x or z, picked
  by the ship's quadrant and the signs of its velocity.
- Flyby_Static_Target (0x43a050): keeps an anchor (CraftProcess +0x144;
  first the ship's place) and a side picked at random once (+0x151). The
  side point is the target plus the perpendicular to anchor->target,
  `length` (min(range, 2 x both radii)) long; the pass ends past it,
  cfgFLYBY_LENGTH_MODIFIER (exe constant 0.8) x the range on; within
  FLYBY_THRESHOLD_SQUARED (625) of that end, it becomes the anchor.
- opensa2: tooFar and attackLocation as above; direct = stand still and
  shoot; the patterns as above, as waypoints (a new one when the last is
  reached). Ours picks the cloverleaf lobe by position only, the flyby
  side by the ship's id (deterministic), and uses the weapon range for
  the ship value at Craft +0x128 -> +0x28 / +0x20.

## Attacking in formation (CraftProcess::PerformManeuvers 0x438ef0)

- A ship whose commander (CraftProcess +0xac) is another ship and whose
  commanded target (+0x8c) is its current target keeps its formation
  slot (MaintainFormationLocation 0x433a60) instead of manoeuvring; the
  commander attacks and dogfights for the group.
- The commander moves closer while any ship of its AI fleet is out of
  range (AIFleet::IsAnyoneOutOfRange 0x4422e0 / 0x442210), when it is in
  mode 1 and at least 150 from the target.
- In play (checked against the original): a group in formation keeps
  its formation while it fights. Which orders set +0xac and +0x8c is not
  traced.
- opensa2: an attack order for several ships with a formation chosen
  (not loose) makes an attacking formation group (World.
  orderFormationAttack): the first slot leads and fights as usual; the
  others attack the same target from their slots around the leader,
  facing the target, until the leader has another target or the target
  is gone. A single ship's own attack order takes it out of the group.
  A follower whose weapons do not reach the target from its slot is not
  held: it closes in by itself and takes its slot again once in range
  (the original instead moves the whole fleet closer; this keeps every
  ship firing).

## Research upgrades (Team::SetUpgradeModifier 0x4987d0)

- An upgrade pod (ResearchPodClass: `isShipUpgrade` +0x450,
  `upgradeLevel` +0x454, `upgradeSystem` +0x458 as an index into
  craftSystemName: SHIELD_GENERATOR, ENGINES, WEAPON_CONTROL,
  LIFE_SUPPORT, SENSORS; `upgradeMultiplier` +0x45c) calls, in
  ResearchPod::Init (0x4b95f0), Team::CreateUpgradePod (a count per
  level and system, Team +0x1f8) and SetUpgradeModifier(level, system,
  multiplier), then updates the team's crafts (UpdateCraftSensors,
  Engines, Shields, Weapons).
- SetUpgradeModifier sets: shields level 2 -> Team +0x208, level 3 ->
  +0x20c; engines (any level) -> +0x218; weapons level 2 -> +0x210,
  level 3 -> +0x214. Used by CraftClass::GetShieldAbsorption (1 -
  (1 - shieldProtection) / +0x208), GetMaxShields (x +0x20c),
  Ordnance::mApplyDamage (damage x +0x210), WeaponClass::GetShotDelay
  (x +0x214, then 1 + rand(0.05)), GetCombatSpeed / GetImpulseSpeed (x
  +0x218), GetWarpSpeed (x +0x21c, which no pod sets). GetScanRange
  multiplies by the sensors modifier of the team's current sensor level
  when that is 2 or more.
- When the pod goes (ResearchPod::Cleanup -> DestroyUpgradePod
  0x498460) and no pod of that level, nor of the next, is left, the
  modifier and the team field return to 1 and the crafts are updated.
- opensa2 works the modifiers out from the live pods every step
  (World.updateUpgrades); with two pods for one effect the higher level
  counts.

## Hits on a dying craft (Craft::DestroyShip 0x4c96f0)

- DestroyShip on a craft already dying (+0x113) takes 0.5 s off its
  death timer (+0x1b8) instead. New shots are not aimed at it
  (Valid_Target needs IsAlive), but ordnance already on its way still
  hits it.
- opensa2: a homing shot that reaches a craft destroyed within the last
  5 s (the longest death sequence) is used up and reported
  (World.dying_hits); mapview shortens that craft's sequence by 0.5 s.

## Phaser flare (Phaser::Init 0x57ecb0)

- When a phaser fires, NodeParticleEffect::AddParticle puts the class's
  `flareSprite` (PhaserClass +0x160) on the firing hardpoint, attached
  to the owner, `Radius` x `flareRadiusMultiplier` (+0x180) across, in
  the owner's team colour with NORMAL_WEAPON_TEAM_COLOR, else the beam's
  colour.
- It lasts x = (1 - `travelTimeFraction` (BeamClass +0x15c)) x
  `lifeSpan`, or 10 s when x is over 5.
- opensa2: drawn at the beam's muzzle for that long (mapview
  drawCombat), tinted by the team colour with NORMAL_WEAPON_TEAM_COLOR
  (read from RTS_CFG.h), else by the shot's `shotColor` palette entry.

## Ordnance light (OrdnanceClass)

- OrdnanceClass reads `lightColor`, `lightFalloffStart` (exe default 100)
  and `lightFalloffRange` (exe default 5) and keeps a light node
  "ord_light" for the shot.
- opensa2: a shot with a `lightColor` lights models fully within the
  falloff start and fades out to start x range (an assumption), added to
  the nebula glow's directional light (mapview shotGlowAt).

## Attacking planets (Craft::GetAction 0x4c6d1c, Planet::DamageHull 0x4b56c0)

- On an enemy planet a craft gets the attack action only with
  `canAttackPlanets` (CraftClass +0x211, default 0); `canOnlyAttackPlanets`
  (+0x212) keeps a craft off everything else (also Valid_Target,
  WeaponClass::CanAttack).
- Damage that gets through a planet's shields comes off its population:
  0.1 per point, down to 0 (Planet::DamageHull). A planet is never
  destroyed: Planet::DestroyShip (0x4b5210) only neutralizes it.
- opensa2: World.mayAttack for orders and the red target cursor (a
  planet needs an enemy holding it); damageLocation takes population
  from planets instead of hull.
