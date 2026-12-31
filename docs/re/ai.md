# Computer players (instant action)

## Choosing AIP files (AI::Choose_AIP_For_Each_Multi_Player_AI 0x44be50)

Called from AI::Process (0x44b750) every AI frame. Per computer team, with
Team+0x248 the slot type (3 easy, 4 medium, 5 hard, 6 neural) and
AI+0xc0[team] its strategy (1 endgame, 2 defensive, 3 exploration,
4 aggressive):

- **Start** (AI::Setup_Teams 0x44cea0): `a2_exploration.aip` and the
  build list.
- **Strength.** Each team's statistics object (AI+0x60[team], vtable
  +0x20) gives a strength; the average is over the teams with a strength
  above 0. The objects are the `strength_team_N` hot floats (AI+0x64 is
  team 1's, 0x735a60), which AI::Compute_Basic_AI_Statistics (0x44b920)
  sets every 200 AI updates to the summed maxHealth of the team's
  crafts. (opensa2 used build costs until this was found.)
- **After 2400 s** (not on easy): endgame, `a2_very_aggressive.aip`.
- **Easy:** `a2_aggressive.aip` throughout.
- **Medium and hard** (and neural): above 0.9 of the average,
  aggressive (`a2_aggressive` / `a2_hard_aggressive`); above 0.65,
  defensive (`a2_defensive` / `a2_hard_defensive`); otherwise
  exploration (`a2_exploration` / `a2_hard_exploration`). Switching into
  defensive or exploration records the team's strength (AI+0xc4) and
  clears the tough flag (+0xc8); staying there on hard calls
  ActToughIfLeftAloneToRebuild (0x44c230): over 1.4 x that strength the
  team acts tough (`<race>_offensive_list` and `a2_hard_aggressive`,
  best strength kept in +0xd4); below the recorded strength or below the
  best / 1.4 it stops and the strategy is chosen afresh (+0xc0 = 0).
- **Attacking with everything** (AI::TeamAttackAll 0x44d8b0). For each
  computer player: after 1800 s, or after 1200 s when its strength is at
  most 0.65 of the average, or after 600 s when at most 0.2 of it, and if
  more than 420 s have passed since its last time. The team passed in is
  the *attacker*: each of its own ships gets AiCommand 6 with a target
  picked at random (RandomSequence::GetUnsigned) from the enemy crafts it
  sees, plus `is_starbase` ones it has seen before (GameObject +0x10);
  with none, Get_Main_Enemy_Base_Location. Already attacking ships are sent
  too. `is_starbase` crafts, producers, construction ships, freighters and
  cargo ships are left out. Its other crafts that are derelict, or whose
  engines or life support do not work (or are switched off, or have
  disable time left), are blown up (Craft::Explode). It returns true when
  the team has neither ships to send nor producers left; the caller then
  sends an in-game session message about that player.

  opensa2 (`teamAttackAll` in src/sim/ai.zig) sends armed ships only, takes
  "seen before" to mean on explored ground, and sends no message. It used
  to have this backwards, every computer player attacking the team that
  was due, which singled out the human (always team 1).

## Build lists (AI::Load_Build_List_For_Multi_Player_AI 0x44bb60)

`<race><suffix>.aip` (the race's name, Race+0x14): `_endgame_list` in the
endgame; on hard (slot type 5) `_defensive_list` while defensive and
`_offensive_list` while aggressive; otherwise
`_instant_Action_build_list`.

Elements are Way_Better_Build_List_Element (Aipdef.h): name, count, base,
m_buildMAX, m_techLevel (positive: the tech level the item reaches;
negative: the highest level at which it is still built).

## Strategy settings

The strategy AIP (with `newdefault.aip` for what it leaves out) drives the
goals and scheduler, the strategic maps and the base building (see those
sections), and `fleetAIRatio`, `patrol_one_in_n` and
`scoutRandomlyRatio` (see Strike forces, Scouting). The hard strategies
set `fleetAIRatio` 0.4; newdefault sets 0.

## Handicaps

The setup's AI Build Time and AI Resource Cost sliders (0..20; × 0.1,
AI_HANDICAP_BASE 0) multiply the computer players' build times and
resource costs.

## Building (AIP::Update 0x4219c0), ported in src/sim/aibuild.zig

Each update:

- **Update_Actual_Units (0x421ba0)** snapshots the team's crew, officers,
  dilithium, latinum, metal and biomatter (AIP +0x8..+0x1c), less what
  producers have queued and not paid for. It counts every unit by class
  (+0x86c, "actual"), counting queued items and the station a busy
  construction ship is building too. It lists the idle producers: shipyards
  with an empty queue, construction ships with no build command (0x19/0x1f/0x4),
  and research stations.
- **m_Update_Desired_Units (0x424950)** clears "desired" (+0x868) and raises
  the AIP tech level (+0x4) for every element with a positive `techLevel`
  whose class exists (m_UpdateTechnologyLevel 0x424810). It then walks the
  list (`the_build_list`) and **stops at the first element that fails**.
- **m_TryToBuildUnits (0x4246f0)** routes by class:
  - research pods go to the research stations;
  - `shipIsBuiltByEvolution` (CraftClass +0x1f6) goes to the "evolution"
    list, and a failure does not stop the walk when GameType vtable +0x14
    is true;
  - `is_starbase` (+0x20d) and `shipIsBuiltByShips` (+0x1f5) go to the
    construction ships;
  - anything else goes to the idle shipyards.
- **m_Ask_For_Some_Of_These_Units (0x424230)** handles one element:
  - The element is satisfied when BuiltMaxAlready is true (per-team built
    counter at +0x58 against `buildMax`), or when its `techLevel` is
    negative and its absolute value is below the AIP tech level.
  - It is skipped under Free Tech (tech setting 4) for research stations
    and pods.
  - It is skipped under unlimited resources (starting-resource index 2)
    for mining stations, planet bases, freighters, cargo ships, trading
    stations, colony ships and `brecycle`.
  - `need = desired − actual + wanted`, then `desired += wanted`, so counts
    add up over earlier elements of the same class.
  - Each pass checks the snapshot against the cost once. Reason codes
    (+0x84c): 1 crew, 2 officers, 3 dilithium, 4 latinum, 5 metal,
    6 biomatter. A failure stops the walk.
  - With `checkTechnologyAvailable` (+0x128, default 1) it then checks
    TechnologyTree::Available (code 8). Available is false for an item
    missing from the tree.
  - It then walks the producer list from the end. Every producer that can
    build the class (ProducerClass vtable +0x3c) gets one order
    (m_Build_Desired_Unit) until `need` is met, with no further resource
    check, so the snapshot can go negative.
  - Each order does: built counter++, actual++, desired++, and removes the
    producer from the list.
  - No producer gives code 7.
- **m_Build_Desired_Unit (0x424100)** takes the cost off the snapshot and
  gives SetCommand(0x19) to the producer. Stations go through
  AI_Base_Building::Build_A_Space_Station.

### Station sites (AI_Base_Building::Build_Generic_Station 0x41d5f0)

- There are up to 10 bases (stride 0x7e4).
- A base whose Strategic_Map death differential (scaled by 0.0005) makes
  IsLocationSafe false is dropped.
- A mining or trading station picks the first base without one
  (HasMiningStation).
- An invalid base gets Start_A_New_Base_If_Necessary:
  - base 0 is the closest starbase;
  - otherwise Try_To_Start_New_Resource_Base or Try_To_Start_New_Planet_Base.
- Planet bases use Get_Best_Planet.
- Other stations try spots on a square spiral of 65-unit steps around the
  base centre, at most 1000 spots. A spot is skipped when it lies within
  MAP_EDGE_BUFFER of the map edge, or when CanPlaceHere (class vtable +0x8)
  fails.
- A tried spot is blocked for 20 updates.
- When no spot works, the next base is tried.

### Resource priority (Compute_Resource_Priority 0x41cd60)

1. Start with `resource_distance_multiplier / distance`.
2. Subtract 0.01 × the strategic death map.
3. Add each resource the team wants × `resource_health_multiplier`
   (× 1.25 when the resource is infinite).
4. Multiply by `resource_dilithium/latinum/metal_tendency` for each of
   those the object holds.

The strategic maps are not ported yet, so the death and threat terms are
left out.

## Strategic maps (Strategic_Map), ported in src/sim/strategic.zig

**Grid.** `strategic_AI_config.txt` sets every map's resolution to 800 and
gives `relaxation_coefficient`/`relaxation_cycles`. The AIP's own values
override these, with `newdefault.aip` as the fallback. A position's cell is
`row = trunc((top − trunc(z)) / res)` and `col = trunc((trunc(x) − left) / res)`,
where top is +0xf0 and left is +0xf4.

**When maps update.** AI_Team::Process_Team_AI updates the maps when
`AI round % recompute_strategy_period == team` (AIP +0xa0, 200 in
newdefault). AI::Process counts one round per AI update. Each update runs
Update_Resources_Map, then Update_Maps_From_Units.

**Maps from units** (Update_Maps_From_Units 0x426910). Crafts on the map
feed these maps:
- **Threat** (+0xd4, float). Every craft that is not ours or an ally's
  (neutral team 0 included) adds `GameObject +0x160 (health) ×
  attackPower (CraftClass +0x208)`. A colonised planet adds the AIP's
  `planetThreatBonus` (+0x12c); opensa2 does not do this yet. The visible
  craft in the cell with the most threat is remembered (+0x7c/+0x80/+0x84).
- **Intrinsic value** (+0xd8): adds `intrinsicValue` (+0x204).
- **Enemy craft** (+0xdc): counts crafts that are not `is_starbase`.
  Both this map and intrinsic value leave out team 0.
- **Empire and enemy empire** (global int matrices): count our starbases
  and enemy starbases (`is_starbase`, +0x20d), with the counts at +0x48
  and +0x4c.
- **Distances to them** (`distance_to_empire`, `distance_to_enemy`):
  Grassfire::Xform (0x42b250), a two-pass 8-connected chamfer. It gives
  the chessboard distance to the nearest non-zero cell, capped at
  max(rows, cols) + 1.
- **Explored** (+0xcc): cells our crafts reach
  (CraftProcess::Do_Timestep → Update_Explored_Map_From_Unit), with the
  explored share at +0x50 and `distance_to_explored`.

**Threat relaxation** (Relax_Threats 0x429560). It runs
`relaxation_cycles` passes, ping-ponging the threat map with a scratch map.
In each pass, every cell with more than 25 threat raises its 4 neighbours
to `v × coefficient` and its diagonals to `v × coefficient / 1.41`
(Relax_Two_Cells 0x42ab00), taking the maximum. Results under 25 become 0.

**Overall threat** (0x426f50). +0x30 is the sum of the threat. +0x38 is
the sum of threat / max(our starbases in the cell, 0.5). Update_Power_Ratio
sets +0x54 to 5 when +0x30 < 0.01, else 10.

**Death differential** (+0xc8, double):
- **LogDeadUnit (0x427ab0)**, from Craft::DoExpire. The value is the
  craft's maximum shields (Craft +0x1cc). The class's `maxShields`
  defaults to `maxHealth`. Its own team's and its confirmed allies' maps
  lose the value at the craft's cell, and confirmed enemies' maps gain it.
- **Update_Death_Differential (0x426c40)** moves every cell toward 0 by
  `danger_diminishment` (+0xa8). It records the largest value (from −1)
  and the smallest (from 999999).

**Base safety** (AI_Base_Building):
- A base's danger (+0x7d8) is the death differential × 0.0005 when it is
  negative, otherwise 0, less 0.01 × the threat. Compute_Resource_Priority
  adds the same term.
- IsLocationSafe (0x41e2d0) keeps a base while |danger| < 3, or < 50 for
  base 0. Otherwise it keeps the base only when |danger / (the highest
  danger at any resource)| ≤ 2.
- Build_Generic_Station clears unsafe bases first.

## Goals and scheduler, ported in src/sim/aigoals.zig

### Goals

**Goal grid.** AI_Team::Insert_Mapgrid_Goals (0x420880) walks the goal map
(goal_map_resolution 800). Each cell gets five STGoals at its centre:
x = terrain min x + (c + ½)·res, z = terrain min z + (r + ½)·res,
y = the middle of the terrain heights.

| Goal | Type | Class | Needs (count; defense) | Done when (Get_Totally_Complete) | Fleet |
|---|---|---|---|---|---|
| AttackBaseGoal | 1 | 1 | `min_attack_force`; threat × `max_matching_force_ratio` | no enemy starbase in the cell | SiegeFleet |
| AttackGoal | 2 | 1 | `min_attack_force`; threat × ratio | no enemy craft | AttackFleet |
| DefendGoal | 3 | 2 | `min_defense_force`; threat × ratio | none of our starbases | DefendFleet |
| EscortGoal | 4 | 2 | `min_escort_force` | the craft is gone | none: the agents get command 4 on it |
| ExploreGoal | 5 | 3 | `min_exploration_force` | not on the frontier | ExploreFleet |
| ResourceGoal | 6 | 2 | `min_resource_force`; threat × ratio | no resource objects | DefendFleet |

Notes on the table:
- Escort goals come from AI_Team::Add_Agent.
- "The frontier" means `distance_to_explored == 1` (Must_We_Explore_Here).
- Scheduler::Associate_Squad_Class_With_Goal_Class pairs squad class 1
  with goal classes 1, 2 and 3.

**Raw priorities.** Every goal type starts from
`to_enemy × distance_from_enemy_priority_modifier + to_home ×
distance_from_home_priority_modifier`. It adds `perimeter_priority` when
`to_home == 1`. A goal that is done scores BAD_UTILITY (INT_MIN). The rest
differs by type:

| Goal | Extra terms (values at the goal's cell) |
|---|---|
| AttackBase (0x412700) | unexplored → BAD; + death × `avoid_danger_priority_modifier` + enemy starbases × `attack_enemy_base_priority` + resources × `resource_priority` − enemy crafts × `attack_troops_priority` + intrinsic × `intrinsic_value_bonus` |
| Attack (0x412d80) | unexplored or an enemy starbase there → BAD; + death × avoid + resources × resource + enemy crafts × attack_troops + threat × `threatModifier` + intrinsic × bonus |
| Defend (0x413110) | − death × avoid + our starbases × `defend_priority` + resources × resource + enemy crafts × attack_troops + threat × threatModifier |
| Escort (0x4134c0) | the terms at the escorted craft + `escort_priority` |
| Explore (0x413930) | off the frontier → BAD; + `exploration_priority` − failures × `explorationFailurePenalty` |
| Resource (0x4148e0) | unexplored → BAD; + death × avoid + resources × resource + enemy crafts × attack_troops |

**Strength.** Squad_Strength holds a count plus attack, defense and value.
`a > b` (0x4162b0) is true when any part is larger. A goal is satisfied
when !(need > committed). An agent (STAgent) adds 1 to the count, 0 to
attack, `attackPower × maxHealth` to defense and `intrinsicValue` to
value.

### Agents

AI_Team::Add_Agent runs from Craft::Init and sorts crafts by Entity flags:
- `is_starbase` crafts (CraftClass +0x20d, the ODF's `is_starbase`;
  only `station.odf` sets it to 1) are left out. The 8472 motherships
  and transmuter set `is_starbase = 0`, so they are agents.
- ConstructionRig (0x40), Freighter (0x80) and CargoShip (0x80000000) get an
  EscortGoal.
- Every other craft becomes an STAgent, squad class 1, in its own squad.
  This includes stations such as turrets and yards.

STGoal::Pretest_Bid (0x415030) refuses evolvers (vtable +0x10 IsEvolver),
mining stations (0x200000), starbases (0x400), and crafts being built or
expiring. Flag 0x400 comes from the Starbase constructor (0x4bd870), so it
is on everything with `classLabel = "starbase"`, the 8472 mothership too
(a ship by its `ship = 1`): it is an agent that never wins a goal, and
the computer never sends it exploring or attacking. Likewise the
MiningStation constructor (0x4b4360) sets 0x200000 on everything with
`classLabel = "mining"`, the 8472 transmuter included, so it stays where
its collectors unload.

Colony ships do bid in the original, but an AI colony ship orders itself
to colonise as soon as it stops (CraftProcess::Stop), so no goal ever
gets it. Our scheduler could take one first, depending on which tick
reached its team, and send it exploring; on mp02esss that cost one start
its home colony in most games and was the main source of a 32-8 bias
between the two starts. Our colony ships therefore never bid.

**Our departure:** stations (anything that cannot move) are also refused
for goals that move: attack, attack base, explore and escort. They can
still take defend and resource goals. In the original a turret or yard
can join an attack fleet, which then never finishes moving in, because
the station is always farther than 700 from the goal. Fleets made before
this rule (old saves) drop their immobile members, except defend fleets.

### Scheduling

These steps run when `round % recompute_strategy_period == team`:
- **Process_Squad_Changes:** dead agents leave their squads, empty squads
  go, and new squads are matched.
- **Process_Goal_Changes:**
  - Prioritize_Goals: for each goal, recompute the Complete flag (and
    form a squad from the goal's agents if it is complete), the raw
    priority and the needed force. Then sort each class by priority.
  - Prune_Goals: the first `MAX_EVAL_<type>` goals of each type that are
    not BAD and not complete are evaluated and get matches. Their
    executing/rejected flags (+0x5e/+0x5f) are reset. The others lose
    their matches.
- **Sort_Matches:** roll back every plan's agents. A plan's value is the
  average of its agents' STGoal::Compute_Matching_Value: priority +
  trunc(Manhattan distance × `distance_from_goal_match_modifier`) + 1.
  Plans are sorted best first.

**Match_Resources** runs on the five rounds where
`(round % period) / 5 == team`. Each pass:
- walks the plans while committed agents < all agents;
- turns down a goal that is not executing once `MAX_EXEC_<type>` goals of
  its type are executing, rolling back its agents;
- otherwise runs Plan::Commit_Agents, which commits every free agent of
  the squad unless the goal is satisfied or done;
- then runs STGoal::Execute_Task (0x414e80): if the goal is satisfied, it
  makes the goal's fleet with all its agents, sends it to the goal (y
  random within the terrain heights, kept on the map) and returns 2 when
  the goal is done (Form_Squad_From_Goal), else 1;
- ends with Free_Undercommitted_Goal (0x4194d0), which rolls back the
  lowest-priority goal that has agents but is not satisfied.

**Until fleets are ported**, opensa2 orders an executed goal's ships
directly:
- attack base: attack the nearest enemy starbase in the cell;
- attack: attack the nearest enemy ship in the cell;
- escort: guard the escorted craft;
- otherwise: move to the goal.

## Fleets, ported in src/sim/aifleets.zig

**Running fleets.** AIFleet::ProcessAIForAllFleets (0x4416f0) deletes
fleets with no ships and runs the rest (vtable +0x24). The base
ProcessFleetAI (0x4420d0) drops ships that died, changed team or that the
fleet type rejects.

**Adding ships.** AIFleet::AddShip (0x441e30) sets Craft::SetAIFleet, so a
ship is in one fleet. It adds health × attackPower to the fleet's strength
(+0x10) and files the ship into a group by its class's `shipType` letter
(+0x42c):
- A → +0x50;
- B, C, D, X → +0x80;
- F → +0x70;
- S → +0x60;
- other crafts → +0x90;
- non-crafts → +0xa0.

**Moving.** SendFleet (0x4423a0) is a FormationManager::Broadcast_Go_Command
with AiCommand 4 (0x2b when the fleet stays in formation).

**Fleet types.** STGoal::Execute_Task makes a new fleet with
GetNewAIFleetForGoal every time a goal executes, which is once per
strategy period. AttackBase makes a SiegeFleet, Attack an AttackFleet,
Defend and Resource a DefendFleet, Explore an ExploreFleet.

**Timings** are the compiled `cfg_` values; RTS_CFG.h overrides only
MIN_MOVE_WARP_DISTANCE (1100):

| Setting | Value |
|---|---|
| ATTACK_RALLY_WAIT_TIME | 4 |
| ATTACK_ATTACK_WAIT_TIME | 7 |
| ATTACK_MAX_ATTACK_DISTANCE | 700 |
| ATTACK_CLOSE_ATTACK_DISTANCE | 300 |
| ATTACK_MOVE_IN_ACCEPTABLE_FAILURE_RATE | 0.25 |
| DEFEND_MAX_RALLY_TIME | 15 |
| DEFEND_WAIT_TIME | 20 |
| DEFEND_UNDER_ATTACK_TIME | 6 |
| DEFEND_MAX_RALLY_DISTANCE | 1000 |
| DEFENSIVE_RADIUS | 750 |
| SIEGE_RECOMPUTE_STATIONS_TIME | 10 |
| EXPLORE_MAX_RALLY_TIME | 60 |
| EXPLORE_WAIT_TIME | 4 |
| EXPLORE_MAX_RALLY_DISTANCE | 250 |
| SIEGE_RALLY_DISTANCE | 1400 |
| SIEGE_MAX_RALLY_TIME | 60 |
| SIEGE_MAX_RALLY_DISTANCE | 1000 |
| SIEGE_TURRET_BUFFER | 400 |
| SIEGE_RECOMPUTE_DEFENSES_TIME | 30 |

### AttackFleet

Stages 0 idle, 1 rally, 2 move in, 3 attack (0x444810):
- **Idle → rally:** once the fleet has a destination.
- **Rally → move in:** after ATTACK_RALLY_WAIT_TIME; the fleet is sent to
  the goal.
- **Move in → attack:** MoveInIsSuccessful (0x444c40) needs fewer than a
  quarter of the ships farther than 700 from the goal and one ship within
  300. Then every ship gets AiCommand 6 (ATTACK) with no target.
  The original measures in 3D. STGoal::Execute_Task gives the goal a
  random height in the middle half of the map's height range, and its
  ships fly there. Ours move flat, so we measure in the plane; otherwise
  the gap in height (625 on a typical map) leaves every ship farther than
  300. Execute_Task also runs Terrain::Keep_Point_On_Map (0x49bad0,
  MAP_EDGE_BUFFER 100, MAP_EDGE_EPSILON 0.1) on the position; we do the
  same for the fleet's destination.
- **Attack → idle:** once no ship was hit (UnderAttack(20)) and
  ATTACK_ATTACK_WAIT_TIME has passed.

### SiegeFleet

Stages 0 idle, 1 rally, 2 breach, 3 attack, 4 defense, 5 retreat
(0x447cf0):
- **Rally:** ChooseRallyLocation (0x448470) puts the rally point 1400 from
  the goal, toward the first ship. The stage ends when every ship is
  within 1000 of it or after 60 s.
- **Breach:**
  - AddDefensesToBreachList fills the breach list (+0xd8).
  - If the list is empty, the fleet goes to attack: StartSiegeAttack sends
    it to the goal.
  - Otherwise TakeOutNextDefense (AiCommand 6 on the defense, after
    SpotTheTarget) uses the A group, else the B/C/D/X group. With neither
    group the fleet goes to defense.
- **Attack:** keeps taking out defenses as they appear, with
  DefendAgainstAttacks.
- **Defense:** goes back to rally.

### DefendFleet

Stages 0 idle, 1 rally, 2 defense (0x4453b0):
- **Rally → defense:** every ship within 1000 of the goal, or 15 s. Every
  ship then gets AiCommand 6.
- **Defense:**
  - AddStationsToDefendList keeps a list of the team's and confirmed
    allies' stations within 750, recomputed every 10 s.
  - DefendAgainstAttacks (0x446060) runs DefendTheseShips on those
    stations, then on each ship group. Ships attack whoever hit them.
  - Every DEFEND_WAIT_TIME with no ship hit in the last 6 s,
    ChooseRandomDefenseLocation picks a random point within 750 and the
    fleet goes there.

### ExploreFleet

Stages 0 idle, 1 rally, 2 wait, 3 scout (0x446680):
- **Rally:** every ship within 250 of the goal, or 60 s.
- **Wait:** 4 s.
- **Scout:** every ship gets AiCommand 24 (SCOUT). A ship whose command
  falls back to 3 (STOP) gets it again.

**Scouting.** CraftProcess::Scout (0x4362a0), for computer players,
explores the map where the ship is. It flees when under attack. It either
picks a random location (`scoutRandomlyRatio`) or uses
Strategic_Map::Find_Random_Nearby_Unexplored_Tile (0x428460): a random
unexplored cell in the nearest ring (up to 16) that has any, avoiding
dangerous nebulae.

**opensa2's versions:**
- AiCommand 6 with no target attacks the nearest enemy in sensor range.
- DefendTheseShips uses the attacker recorded on the hit craft
  (`last_attacker`).
- Breach defenses are enemy stations with weapons whose range + 400
  covers the goal.
- Scouts pick a random point with `scoutRandomlyRatio`, and when no
  unexplored cell is in reach (the game widens its search by 500 at a
  time up to the map's diagonal, then picks a random point).

## Strike forces (AIStrikeForceFleet)

- **Joining.** CraftProcess::Init (0x42f780), for computer players outside
  missions: a craft with the `scout` class flag (CraftClass +0x210) is
  marked (+0xdc) 1 with chance 1/`patrol_one_in_n` (AIP +0xd0), else 2;
  then with chance `fleetAIRatio` (AIP +0xe0) a craft not marked 1 goes to
  AddShipToStrikeForceSystem (0x443ac0). That skips non-combat crafts
  (IsNonCombat: cargo, colony, construction, evolver, freighter, repair),
  `is_starbase` crafts (+0x20d) and starbases or mining stations (Entity
  flags 0x400, 0x200000, 0x400000); finds the team's strike force with
  fewer than sk_MAX_STRIKE_FORCE_SIZE (16) ships or makes one; a ship
  joining a busy one moves to it (AiCommand 0x2b). The ship becomes
  special forces (+0x1bc), so the scheduler leaves it out.
- **Goals.** ProcessAIForStrikeForceFleets (0x443770), right after the
  scheduler each strategy period: of Get_Top_Goals (20), the attack base
  and attack goals in order. Each of the team's strike forces that is idle
  (+0xcc 0) or on a goal whose raw priority (+0xd0) is below 0.8 × this
  goal's takes it (SetAttackStage(0), go to the goal, +0xcc 1, +0xd0 the
  priority) and adds its strength (+0x10); once that passes the goal's
  needed defense (goal +0x18 Get_Defense) the next attack goal is used.
- **Running.** ProcessFleetAI (0x443eb0): the AttackFleet stages; when the
  attack stage is back to idle the strike force is idle again.
- **Distress calls.** AI::Send_Distress_Call (0x44d1f0), on every hit to
  a craft of a computer player of slot type 4..6 by a craft: at most once
  per strategic cell in 10 s (30 in missions; Get_/Set_Distress_Call keep
  a time per cell). A station's call forces a strategy recomputation.
  The team's crafts within 2 × the cell size (or the script's distress
  range) that are free (not stations, constructors, freighters, cargo
  ships or special forces, no current process) attack the attacker
  (AiCommand 6); then, unless the victim is scouting (AiCommand 0x18),
  SendStrikeForcesToDistressCall (0x443a50) sends the team's idle strike
  forces to the victim.
- **Siege retreat.** SiegeFleet::StartSiegeRetreat (0x449320) only writes
  a log line and SiegeRetreat (0x449360) is empty: sieges never retreat.
- opensa2: strike forces are not saved; after a load their ships (still
  special forces) gather into new ones.

## Recycling resources (Shipyard::AIRecycleResources 0x4bbf80)

Shipyard::Simulate calls it every frame. For a recycler (class flag
0x1000000, `recycler`) of a computer player (GameObject::IsAIControlled)
that is not special forces (+0x1bc):
- **NeedResourceExchange (0x4cab20).** `plenty` above 1200 while `short`
  is below 100 or `plenty / short` is above 5.
- **Metal → dilithium.** First with metal plentiful and dilithium short:
  100 dilithium for 100 / `recycleExchangeRate` metal. Short of that, it
  says InsufficientMetalToBuy (to its own team, so nobody hears it) and
  does nothing else this frame.
- **Dilithium → metal.** Otherwise the same the other way round
  (InsufficientDilithiumToBuy).

No AI code queues the decommission order: the computer never recycles
ships or stations (CraftProcess::Decommission is reached only from
Handle_New_Command).

## Scouts (CraftProcess::Scout 0x4362a0, ExploreFleet)

- ExploreFleet: rally (cfg_EXPLORE_MAX_RALLY_DISTANCE / _TIME), wait
  (cfg_EXPLORE_WAIT_TIME), then StartExploreScout (0x446de0) gives every
  ship command 0x18 (scout); ExploreScout (0x446e70) gives it again to a
  ship whose command is 3 (stopped), so explorers keep scouting.
- Scout: a ship hit within the last second (UnderAttack(1)), with the
  process +0x18 set and not fleeing yet (+0xec), flees to
  GetFleeLocation (0x434bd0): its team's nearest shipyard (starbases
  included, GetClosestShipyard) out by 1.2 x the yard's radius on the
  scout's side, at warp past 1000 (TryWarp). Otherwise, for AI ships,
  scoutRandomlyRatio picks ChooseRandomLocationOnMap, else
  Find_Random_Nearby_Unexplored_Tile.
- The explore goal's priority, frontier (Must_We_Explore_Here:
  distance_to_explored == 1), explored marking (only the craft's cell),
  matching value and Pretest_Bid were checked against opensa2 and agree.
- opensa2: aifleets scoutFlee (Entity.scout_fleeing, save version 53;
  a hit since the last think counts, as the AI thinks every 2 s).
- Scouting area (Handle_New_Command 0x430000 for the scout command):
  the scout's position when the order starts (+0xd0) and a radius of 500
  (+0xcc); each hop a random unexplored cell within the radius of that
  place, not in a dangerous nebula (Find_Random_Nearby_Unexplored_Tile
  0x428460, Nebula_Map::IsAffectedByDangerousNebulae); none left: the
  radius grows by 500, up to the map's diagonal (Scout 0x4365b1).
  opensa2: Entity.scout_centre / scout_radius (save version 54),
  World.dangerousNebulaAt.
- The strategy recompute (AI_Team::Process_Team_AI 0x41edf0) runs when
  AI +0xd8 (a counter AI::Process advances once per AiMission::Update,
  0x44b900) modulo the plan's +0xa0 equals the team's index, or on a
  distress call (ForceStrategyRecomputation 0x41ede0, the +0xe8 flag).
- Our departure from the original: a scout takes no explore goal while
  its team has no finished shipyard (aigoals agentValue). The instant
  action build lists want one scout early and have no buildMax for it,
  so the walk stops there (code 8) for good if the scout is lost before
  a shipyard exists. OpenSA2 computer players therefore go on down the
  list past an element the tech tree does not allow yet, as they do past
  a station with nowhere to go (code 7); the original's stop there. With the original's rules (above) our starting
  scouts still drifted to the enemy bases within a minute or two and
  died; what keeps the original's at home was not found.
- simrun: SIMRUN_DEATHS=1 prints each craft lost, where and by whom;
  SIMRUN_SCOUTS=1 every scout's place, fleet and search radius each 5 s.

## Borg shipyard placement on mp04pie (open)

In a four-race medium test the Borg computer player stops at its
shipyard (build list code 7: no construction ship could place it). Its
starbase sits about 330 from the map edge; of the 1000 spiral spots 436
are off the map and the rest blocked (the starbase's footprint and
buffer, a planet, a moon, the edge). Our spiral skipped 500 from the
edge instead of MAP_EDGE_BUFFER (100): fixed, not enough on its own.
Checked and agreeing with the original: footprints (CraftClass::
GetFootprint), nebula blocking (Nebula::InitializeGeometry ->
Path_Planner::Add_Rectangle, which blocks placement by the nebula's
radius unless `canWeBuildInHere`, default false). Not yet checked: where
the original puts base 0's centre, and whether moving ships really
block a spot in the original.

## OpenSA2 computer players (our own, not the original)

The skirmish setup offers, after the original's Easy, Medium and Hard
computer players, the same three marked "(OpenSA2)". They run the
original's AI (the same AIPs and build lists) with these departures,
each aimed at a stall the original cannot get out of (ai.State.style;
`SIMRUN_STYLE=1` makes every simrun computer player ours):

- Scouts: a scout does not go exploring while its team has no finished
  shipyard (a scout lost that early cannot be replaced).
- Station spots: when the spiral round the base has no room, the
  spirals round the team's other stations are tried, nearest first.
- A station with nowhere to go is passed over: the walk goes on down
  the list instead of waiting on it (code 7) for good.
- Lost units of a capped element (buildMax) are replaced: the units
  still there count for the last elements of their type, so the
  earliest is reopened.
- The price of the list's first mining station is kept back from
  everything else, and a mining station is weighed against what the
  team has rather than against unpaid orders.
- A mining station that can take a resource the team mines nowhere
  opens a new base for it (a site with that resource first, x 10).
- Waiting on a resource the team mines nowhere, an idle construction
  ship founds a new mining base for it, or for metal a planet mining
  station at the nearest free planet with metal.
- Collectors mine planets only on order, which the original computer
  player never gives: a team that can carry metal but mines it nowhere
  sends one of its collectors (when it has two or more) to the nearest
  planet with metal that is not another team's colony.
- A team that cannot mine metal at all (no planet mining station: the
  Borg) builds towards a recycling station, once it has a shipyard and
  can pay for the whole way there, so World.aiRecycleResources can
  trade its dilithium for metal.
- Elements the tech tree does not allow yet are passed over (a lost
  starting scout needs a shipyard further down the list).
- Medium and hard (aibuild.Tactics.forPlayer; easy stays as it was):
  - Another shipyard: when the walk waits on a ship no producer is free
    for (code 7) and the team has the producer's price twice over, an
    idle construction ship puts up another one at home (up to 3).
  - Another starbase for crew: when the walk waits on crew (code 1) and
    the team has a starbase's price twice over, likewise (up to 3).
    Crew comes only from starbases (the race's crewAccumulationRate
    each) and colonies, so building faster than that leaves resources
    unspent; hard, which pays 60% and builds in 70% of the time, hits
    it first.
  - Tested in simrun (12 games: two maps, both starts, three seeds,
    against the same AI without it): medium with the shipyard won 12 of
    12 at 40 minutes and 10 at 60; hard with both won 12 and 12.
    Colonising every free safe planet (`colonize`, off) and the
    starbase alone made no difference. `SIMRUN_TACTICS<team>=colonize,
    crew_base,extra_yard` adds strategies to a simrun team.

On mp04pie (four races, medium) the OpenSA2 Borg place their shipyard
and reach tech 2 within three minutes; the original's stay at tech 1.
With a collector on the nearby planet their metal holds through a
10-minute run; crew is then what holds them back.
