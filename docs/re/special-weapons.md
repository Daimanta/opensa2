# Special weapons

How the original's special weapons work, one by one, and what opensa2
does. Values are the stock ODF keys, not their values.

## Using one (CraftProcess::FireCommandedSpecialWeapon 0x439190)

A special weapon ordered at a target becomes the craft's commanded
special weapon (CraftProcess +0x94). CraftProcess::Attack calls
FireCommandedSpecialWeapon every frame, so the ship goes after the
target like an attack until Craft::FireAtSpecial succeeds. Afterwards
it attacks the target if it is an enemy, else it goes back to what it
was doing.

opensa2: World.commandSpecial fires at once when it can. If the only
problem is range, the ship gets duty `special`: it flies at the target
and fires once within range. Any other order ends it. The range is
counted hull to hull, as for weapons.

## Black hole generator (BlackHoleCreator 0x573980)

A `toggleweapon` whose ordnance has class `blackholecreator`. Stock
ships: the Romulan and Cardassian super-weapon ships.
- **Class keys** (BlackHoleCreatorClass 0x573610). `visualFactor`,
  `initialScale`, `maxScale`, `expansionTime`, `retractionTime` and
  `centerEffectOnTarget`. The growth rate is (max - initial) /
  expansionTime, the shrink rate (max - initial) / retractionTime.
  `timeAtMaxSize` is read under the key "timeAtMaxSize " (with a
  trailing space), which no ODF can match, so it is always 0: the hole
  starts to shrink as soon as it is full size.
- **First frame.**
  - The scanner range is maxScale x the ordnance's `radius`.
  - The computer says BlackHoleCreatorWarning (0x2d, a `Global` event)
    about the owner.
  - The hole forms at the owner's position. With
    `centerEffectOnTarget` and a target that is not a planet, it forms
    at the target's position instead.
  - The owner explodes (Craft::Explode, vtable +0xf4).
- **Each frame.**
  - The scale moves toward the maximum, then back. Once at or below
    `initialScale` the hole expires.
  - Every object with flag 0x8 that is not dying, and whose centre lies
    within `radius` x scale on the map plane (x and z only), takes
    (damageBase + random x damageVariance) x frame time. The threshold
    and crew modifiers apply, friend or foe. The ordnance's damage keys
    are lookups by target class (opensa2 reads their defaults).
- **Look** (Submit 0x573910). The ordnance's `shotGeometry`, scaled by
  visualFactor x scale, drawn once the scale is at least 0.01.
- **opensa2.** As above. The damage goes to ships and stations.

## Temporal displacement (TemporalDisplacement 0x586d90)

A `cannon` with `targetLocation`, whose ordnance has class `temporal`.
Stock: the Federation super-weapon station.
- **Keys.** It has no class keys of its own: the ordnance's `Radius`
  (OrdnanceClass +0x148) and `lifeSpan` (+0x1c).
- **Hit** (0x586e00, first frame, at the aimed point).
  - The computer says TemporalDisplacementWarning (0x2c, `Global`) at
    the point, for the owner's team.
  - Every object with flag 0x8 that is not dying, not the owner and not
    the owner's ally (GameObject::isAlly), and whose centre lies within
    `Radius` on the map plane, gets a TimedPause of `lifeSpan`.
- **Pause** (TimedPause 0x6100f0). It switches off all the craft's
  weapons but the cloak. While a craft has one, GameObject::SimulateAll
  runs only its effects, not its Simulate: it does not move, fire,
  repair, build or think. A paused craft cannot be selected
  (GameObject::SetSelected, cOverViewImp::mNormalModeLeftClick).
- **Look** (Submit 0x586d40). The ordnance's `shotGeometry`, scaled to
  `Radius` / the model's bounding radius, for the ordnance's
  `lifeSpan`.
- **opensa2.** As above, for ships and stations (Entity.paused). Paused
  craft can still be selected.

## Effect weapons

Most special ordnances do not damage. Their Hit or Simulate attaches a
SpecialObjectEffect to the craft hit, or does a one-off thing. opensa2:
SpecialKind `effect` with a types.EffectSpec. The ordnance's own flight
is not simulated: the effect lands at once.

### Delivery

- **One target.** Cannons, launchers, beams and toggles with a target.
- **Area** (AreaEffectCannon / AreaEffectMissile::Simulate 0x665c70).
  The weapon fires at every object with flag 0x8 that is not dying and
  not the ship itself, within the weapon's range hull to hull, at most
  `maxTargets` of them.
  - `hitCondition` 2 skips allies, 1 skips enemies.
  - Two WeaponClass flags (+0x200, +0x201) decide whether planets count.
  - AreaEffectCannon reads `waveRange` into the range and shows its
    `waveName` explosion.

### The effects

SYSTEM_TYPE (TimedDisable::Simulate 0x60eb80): 1 weapons, 2 engines,
3 shields (dropped to 0), 4 shields, 5 life support, 6 sensors.
TimedDrain uses 7 crew, 8 shields; ConvertEffect also uses 9 special
energy. "specialValue" is OrdnanceClass +0x14c.

| Class label | Class | Effect |
|---|---|---|
| warpcoreoverload, posijammer, containbreach, myotron, shieldh | WarpCoreOverload, PositronicJammer, ContainmentBreach, Myotron, ShieldHarmonic | TimedDisable of engines / sensors / life support / weapons / shields for specialValue; not planets |
| rfield, repulsionwave | RepulsionField, RepulsionWave | TimedDisable engines for specialValue, plus a push by `repulsionForce` (opensa2: moved repulsionForce / 10 away at once, an assumption) |
| polerontorpedo | PoleronTorpedo | TimedDisable of a random one of shields, engines, weapons, life support, sensors |
| micro | MicroOrganism | TimedDrain of `affectedSystem` at `DrainRate` for `DrainTime` |
| shieldinv | ShieldInversion | VampireEffect: shields (8) at `drainRate` from the target to the ship |
| borgbore | BorgBore | VampireEffect: crew (7) at specialValue |
| esconverter | EnergyShieldConverter | ConvertEffect: the target's special energy (9) into the ship's shields (8) at specialValue |
| remodulation | ShieldRemodulation | TimedInvincible for specialValue |
| deathchant | DeathChant | TimedHyper for specialValue with `FireModifier`, `RepairModifier`, `TurnModifier`, `DamageModifier`, `SpeedModifier`, `HitModifier` (opensa2: all but turning) |
| override | ComputerOverride | TimedChangeTeam: the target joins the owner's team for specialValue |
| insanity | PsionicInsanity | TimedGoRabid (and a change of team) for specialValue: it attacks anything |
| RomulanSpy, clairvoyance, CvoyantLink | RomulanSpy, Clairvoyance, ClairvoyantLink | LineOfSightEffect: the owner's team sees what the target sees |
| psiDisrupt | PsionicDisruption | TimedCrewDisruption (CraftProcess::SetPsiDisruption); opensa2: no weapons |
| fedrepairteam | FedRepairTeam | RepairAllSystemsComplete and `shieldsReturned` x full shields |
| fedshieldemitter | FedShieldEmitter | 100 shields to an ally (AddShields(100)) |
| borgenergyemitter | BorgEnergyEmitter | specialValue special energy to an ally |
| PsychonicBlast | PsychonicBlast | KillCrew of `percentage` of the crew |
| KlingonCommandoTeam | KlingonCommandoTeam | a BoardingParty of `partySize` Klingons |
| accelcannon | AccelCannon | on a planet: up to `MaxCiviliansKilled` population and `MaxCrewMembersKilled` crew |

The computer decides by each class's CombatUtility (CraftProcess::
AIFireSpecialWeapons 0x438410, CheckSpecialWeaponUsage 0x4381b0): the
offensive ones at its target, the toggles, remodulation, death chant and
the ally helpers by their own rules (World.aiEffectUse). SpeedBoostClass's
CombatUtility returns 0 and the cloak has none, so the computer never
uses those on its own; opensa2 matches.

## Weapons with their own behaviour

These are mostly weapon classes with no damaging ordnance. opensa2 has
a simpler version of each. Where it differs from the original, the
table says so.

| Weapon class / ordnance | Original | opensa2 |
|---|---|---|
| `drones_weapon` (Drones) | `numDrones` bees weld onto the target; a TimedDamageEffect with the weapon's damage keys for `duration` | damageBase x numDrones a second for `duration` |
| `biopulse` (BioPulse) | 8472 ships in formation charge, then fire a combined pulse (`frigateOrdnance`, `battleOrdnance`, `damageRate`) | `damageRate` a second at the target for 5 s (simplified) |
| `nanitesordnance` (Nanites) | TimedScrambleInterface: scrambles the human player's interface for the target | the target's crew is disrupted (no weapons) for specialValue |
| `holoemitter` (HoloEmitter), `hologen_weapon` (HoloGenWeapon) | TimedHoloEffect: shown as another class | the target as the owner's class / the ship as the target's class, drawn so for other teams |
| `manheimeffect` (ManheimEffect::CloneShip) | a temporary copy of the target | a copy on the owner's team for `effectTimer` |
| `transwarpdrive`, `trans_rift` (TranswarpDrive, TransientRift) | the ship goes through a conduit or temporary rift to the point | the ship moves to the point |
| `wormholegen` (WormholeGenerator) | wormholes carry the fleet to the point | the ship and allied ships within 600 move there, keeping their places |
| `quantumeffect` (QuantumEffect::OpenWormholes) | `shipID` ships come out of wormholes | one `shipID` ship beside the owner |
| `separatingweapon` (SeparatingWeapon) | the Galaxy splits into the saucer (fsaucer) and battle bridge (fbbridge) | so, both at the ship's hull fraction |
| `fusingweapon` (FusingWeapon) | ships of a class fuse into `fusedClass` for `fusingMetalCost` metal | the ship and the nearest ally of its class within max(`finalDistance`, 600) |
| `utribeam` (UtritiumBeam) | an Utritium ball (`objectName`) at the point: `damageValue` a second within its `Radius` for `lifeTimer` | so, as an ion storm |
| `NebCreator` (NebulaCreator) | a nebula (`nebulaID`) grows, stays and shrinks at the point | the nebula for growTime + stableTime + shrinkTime |
| `nebulaflux` (NebulaFlux::Hit) | `damage` to crafts in a nebula within `damage_range` | so |
| `gravmine` (GravityMine, MineLayer) | a mine that slows (SlowEffect, `slowPercent`) the enemy that meets it; SlowEffect::IncreaseEffect (0x60d9c0) multiplies the speeds by (1 - slowPercent / 100), at least half the combat speed, for good | so; the mine lasts its lifeSpan |
| `reflectweapon` (ReflectWeapon) | toggle: `reflectionRatio` of each hit turned away, `reflectHitOwnerRatio` of it back at the shooter | so |
| `rangedobjectaffector` (RangedObjectAffector) | toggle: every `timeBetween`, allied crafts in range get the affector (`affectorType` 0 CloakEnhancer: craft +0x240 = 0.5; 1 WeaponEnhancer: `damageFactor`, `rangeFactor`; 2 SensorScrambler: `percentReduction` off enemies' hit chance) | weapon enhancer (damage only), sensor scrambler, and the cloak enhancer: CloakEnhancer::AffectAlliedCraft sets craft +0x240 to 0.5, the time Craft::FireAtRegular lets a fully cloaked craft fire, so cloaked allies in range can fire |
| `PointDefenseLaser` | shoots down enemy torpedoes in range | toggle: the nearest enemy torpedo in range, once per shot delay |
| `fluxwave` (FluxWave) | a wave around the ship knocking out enemy weapons and engines | toggle: every second, enemies within radius x maxScale lose weapons or engines for `duration` |
| `phasecloakdevice` (PhaseCloakDevice) | a cloak with an energy drain (`energyDrainRate`) | so: off when the energy runs out |
| `techassim`, `tech_assim_beam` (TechAssimWeapon, TechAssimBeam) | the target's special weapon is assimilated (Carrier::AddExtraWeapon) | the target's first working special (not a colony pod) becomes an extra special of the ship (Entity.extra_odf/extra_index, World.specialsOf) |

Toggles are switched on by using them and off by using them again.
While on they use their specialEnergyCost every second, and they switch
off when the energy runs out. The flux wave pays per wave, one wave per
shot delay.

## Flight

Effect ordnance with a `shotSpeed` under 5000 (torpedoes, missiles)
flies to its target as a World.special_shots entry, and lands when it
gets there. Point defense shoots these down as well as ordinary
torpedoes. Faster ordnance (beams) lands at once.

## The computer (CraftProcess::AIFireSpecialWeapons 0x438410)

For each special weapon, the AI asks the weapon class for a
CombatUtility: once with no target, once at the current target, and
once at each other candidate. It fires the best one when that is above
0 (Craft::AIFireAtSpecial). There are 68 CombatUtility functions.
opensa2 follows the few it has read:
- **RegenerationWeaponClass** (0x6633e0): 100 special energy, hit in
  the last second, and shields at half or less.
- **ShieldDisruptorClass:** a target with shields up.
- **SelfDestructClass:** below a fifth of the hull.
- **ShieldRemodulationClass:** shields below half, under attack.
- **DeathChantClass:** not already hyper.
- **ReflectWeaponClass:** under attack and low.
- **PointDefenseLaserClass:** under attack.
- **The emitters and repair team:** an ally that needs it.
- **Attack effects:** at the current target.

The toggles above are switched only for computer players.

## Interface scrambling (TimedScrambleInterface 0x610520)

Nanites on a craft of the user's team scramble every DisplayInterface
(the interface panels) while the effect lasts. opensa2 shakes the HUD
instead.


## Looks

- **Area waves.** AreaEffectCannon builds its `waveName` explosion at
  the ship with the weapon's range as the radius, and
  RangedObjectAffector does the same with `wave_Effect` on each pulse.
  In the stock files all of these are `shockwavexplode`. opensa2 draws
  them as artillery rings without damage (World.shockwaves with damage
  0).
- **Beams.** Effect beams show the ordnance's `Sprite` from the ship to
  the target for their lifeSpan (0.5-3 s).
- **In flight.** Effect torpedoes and missiles in flight show their
  ordnance `Sprite`, or a streak.
- **On the craft.** An effect's `particleArt` (a SOD with particle
  emitters: micro-organisms, computer override, psionic disruption) is
  an ST3D_Instance on the craft while the effect lasts. opensa2 draws
  the SOD's emitters at the craft (Entity.art).

## The computer, continued

More CombatUtility functions, as opensa2 uses them:
- **Never** (the AI leaves them to players): SeparatingWeaponClass
  (-1), FusingWeaponClass, TransientRiftClass and BioPulseClass (0).
- **WormholeGeneratorClass.** 2, toward the largest enemy base the team
  knows (AI_Team::Get_Largest_Known_Enemy_Base_Location). opensa2: the
  largest visible enemy station more than 3000 away.
- **While fighting:**
  - QuantumEffectClass: a random chance.
  - GravityMineClass: 0.1.
  - HoloEmitterClass: random x 0.1.
  - ClairvoyanceClass: enemies within 2000.
- **At the current enemy target:**
  - HoloGenWeaponClass: 0.1.
  - ManheimEffectClass: when the target's shields are down.
  - UtritiumBeamClass, NebulaCreatorClass.
  - DronesClass, NanitesClass, TechAssim*Class.
  - NebulaFlux: when the target is in a nebula.
- **Where enemies gather:** BlackHoleCreatorClass (0.5),
  TemporalDisplacementClass and IonStormTorpedoClass. opensa2: two
  enemies (three for temporal displacement) around the target.
