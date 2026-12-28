# Nebulae: effects on craft

Nebula_Map::Apply_Nebula_Effects_To_All_Craft (0x482b50) runs every
frame over every Craft, stations included. The map keeps, per 50 unit
cell, a count for each nebula class. A craft takes a class's effects
once when the count is not 0, so overlapping clouds of one class do not
add up. In the stock maps five or more usually overlap.

A craft under a phase cloak (+0x10f, PhaseCloakDevice::Simulate
0x66bef0) is not affected.

- **Damage** (NebulaClass::DamageAction 0x49e7b0). `damageValue` (plus a
  random share of `damageVariance`, 0 in the stock files) x the frame
  time, as an ordinary hit: shields first, then a hit location. Metreon
  is the only stock nebula that does damage, 25 a second.
- **Crew.** `disableCrew` (radioactive) disables life support.
  Craft::HandleLifeSupport (0x4c9540) then kills `lifeSupportLoss`
  percent of the crew aboard plus 1 per second (ships 2, stations 5),
  x the team's life support upgrade from level 2 (0.5, 0.25;
  CraftClass::GetLifeSupportLoss 0x4c0ba0). Planets are exempt.
- **Recovery** (metaphasic). `regenValue` 15 shield points a second
  (Craft::AddShields 0x4c8a20) and `repairValue` 3 points a second for
  every subsystem (RepairAllSystems 0x4c8da0); not for derelicts.

opensa2: `World.updateNebula`, `updateSystems`. Planets take no nebula
effects there. `damageVariance`, `damageThreshold`, `damageCrewModifier`
and `damageHullModifier` are not read; no stock nebula sets them.
