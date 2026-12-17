# Computer voice announcements

The computer voice says events.dat events through `ComputerVoice::Say`
(0x45d8c0 and its overloads, 0x45d950-0x45db20). Each topic number maps
to an event name in `ComputerVoice::s_eventName` (0x6f5108). The event's
id is looked up once (`GameEvent::Find`).

## GameEvent::TriggerEvent (0x4799a0)

Say with an object calls TriggerEvent with the object's position, team
and race (its own when none is given):
- **Team.** Only the user's team hears it, unless the event is `Global`.
- **Interval.** Not again within the event's `TriggerInterval` (per
  event, not per object).
- **Sound.** One of the event's `Sound <race>` lines, in that race's voice
  (mTriggerRaceSound).
- **Marker.** `Marker radius r shrink s time t color r g b` adds a minimap
  MessageMark (MapRadar::AddMessageMark). It is a 20-sided circle of r
  pixels round the place, one pixel smaller every s seconds, back to full
  size until t seconds are up (MessageMark::update 0x4e91b0, render
  0x4ea560).
- **Text.** `Text` goes to the chat display.
- **SaveLocation.** Remembers the place (mSaveLocation 0x479760): the last
  four, newest first. `switch_camera_shot` (Space) in the overhead view
  sends the camera to them in turn (cOverViewImp 0x525fa6).

Nothing is said while a cutscene plays (View_Record 2).

## Topics and where they are said

| Topic | Event | Said by | opensa2 |
|---|---|---|---|
| 0x00 | ShipConstructionBegin | Shipyard::StartBuild (starbases are shipyards) | yes |
| 0x01 | ShipConstructionComplete | Shipyard::FinishBuild, about the new ship | yes |
| 0x02 | FacilityConstructionBegin | ConstructionRig::StartBuild | yes |
| 0x03 | FacilityConstructionComplete | ConstructionRig::FinishBuild, about the station | yes |
| 0x04/0x5b | ResearchBegin / ShipUpgradeBegin | ResearchStation::StartBuild (pod's `isShipUpgrade` picks) | yes |
| 0x05/0x5c | ResearchComplete / ShipUpgradeComplete | ResearchStation::FinishBuild, about the pod | yes |
| 0x07/0x5d | ResearchCancelled / ShipUpgradeCancelled | ResearchStation::CancelBuild | yes |
| 0x06 | ConstructionCancelled | Producer::CancelBuild | yes |
| 0x5b-0x5d | ShipUpgrade* | Evolver (8472 embryos) | yes |
| 0x08 | BaseUnderAttack | registerTargetHit on a station; IonStorm::EffectAction on a station | yes |
| 0x3d | PlanetAttack | registerTargetHit on a planet | yes |
| 0x23 | EnemyEngaged | registerTargetHit on a craft; registerOwnerHit about the shooter | yes |
| 0x09, 0x0a, 0x36-0x38, officers | Insufficient* | Producer::StartBuild | yes (once per item) |
| 0x33-0x35 | Insufficient*ToBuy | TradingStation Buy/Sell, Shipyard::RecycleResource | yes |
| 0x18-0x1a | ComputerRed/Yellow/GreenAlert | Handle_New_Command when the craft has no own alert voice | yes |
| 0x29 | StationRecrewing | Handle_New_Command, recrew | yes |
| 0x2a | CannotRepair | Handle_New_Command, repair with no shipyard | yes |
| 0x13/0x14 | Ship/StationDecommission | Handle_New_Command, decommission | yes |
| 0x1c-0x21 | *Transferred, UnitsTransferred | CommDisplay giving | yes (the giver) |
| 0x25 | SelfDestructBegun | SelfDestruct::Simulate | yes |
| 0x26 | SelfDestructCancel | SelfDestruct::Simulate: the weapon used again during the countdown stops it | yes |
| 0x2f | FerengiArrives | SalvageProcess::Stop | yes |
| 0x30 | PlanetaryShields | Planet::FinishBuild | yes |
| 0x39 | ColonizeStarted | ColonyShipProcess::mColonize, when the planet had no colonizer | yes |
| 0x3a | PlanetColonized | mColonize, when the planet changes hands | yes |
| 0x3b | ColonyLost | Planet::NeutralizePlanet (Planet::Simulate, a colony with no colonists; DestroyShip); BoardingParty::mTakePossession of a planet, to its old owner | yes |
| 0x3c | PlanetConquered | BoardingParty::mTakePossession of a planet, to the captors | yes |
| 0x3e | EnteringDangerousNebula | NebulaClass::DamageAction, nebula type 1 or 2, once (craft +0x223) | yes |
| 0x3f | NebulaDeathImminent | NebulaClass::DamageAction, crew (crew-killing nebula) or both shields and hull (damaging nebula) below `percentNebulaWarn` (CraftClass +0x3e0 → craft +0x1f0, default 0.3) | yes |
| 0x15-0x17 | Moon/LatinumNebula/PlanetDepleted | ResourceInterface::MineResource (0x4d65f0), for dilithium, latinum and metal: the take that leaves the resource empty or below its trickle amount (class +0x18), about the miner (GetMiner) or else the planet's mining station | yes |
| 0x12, 0x24, 0x27 | CantBuildThere, InvalidAction, UnableToTransport | PopupPalette::BroadcastCommand and mSayCantCommand (0x4fdc10): a click with a disabled action (bit 0x4000): build (25) → CantBuildThere, move or warp (4, 5, 43, 44) → InvalidAction, transport (13) → UnableToTransport | yes |
| 0x2d | BlackHoleCreatorWarning (`Global`) | BlackHoleCreator::Simulate, first frame, about the owner | yes |
| 0x2c | TemporalDisplacementWarning (`Global`) | TemporalDisplacement::Hit, at the point, for the owner's team | yes |
| 0x2b, 0x2e | MassTranswarp, SubspaceRipple warnings (`Global`) | RepulsionWave::Init (no MassTranswarp caller found) | no (weapons not simulated) |
| 0x11, 0x1b, 0x22, 0x28 | InsufficientSpace, InsufficientSpecialEnergy, EnemyDetected, ComputerAcknowledge | no caller found with a fixed topic | - |
| 0x40-0x44, 0x50-0x59 | game type messages | GameType*, CeaseFireMonitor, CommDisplay | partly (eliminated, cease fire) |
| 0x45-0x4f | CTF* | capture the flag | no |

opensa2: the sim queues `World.announcements` (Topic, team, place,
entity). Mapview's `announce` does TriggerEvent's part, and command
answers are said in mapview where the order is given.

## Planets and boarding

Planet derives from Craft: a colonised planet takes its colonists' team
and crew, so transporters can beam to it. The race flags still apply,
and an enemy colony's shields must be down. Boarding parties fight its
colonists like a ship's crew (BoardingParty::Act). Taking it
(mTakePossession 0x60c710) works like this:
- The old owner hears ColonyLost and loses a colony in the debriefing
  (data 0x12).
- The planet becomes the captors'.
- The captors hear PlanetConquered and are credited with the colony
  (SetColonized).

opensa2 keeps a planet's team neutral and its owner in `colonized_by`.
`World.ownerTeam` stands for the planet's team wherever transporters,
boarding and announcements look at it. A capture order on a planet is a
transport order, since planets are not attacked to board them.

## Disabled actions (cursor and answer)

The GetAction functions give an action with bit 0x4000 when it cannot be
done; its cursor is the c_no* one, and a click says the line above
instead of ordering:
- **Move** (Craft::GetAction for a point, 0x4c6ec0): 0x4004 (c_nomove)
  when the point is not a valid pathing target (Path_Planner::
  Is_This_A_Valid_Pathing_Target 0x40d470: off the map) or the 8472
  mothership may not move. opensa2 also refuses while every mover is on
  priority repair.
- **Build** (ConstructionRig::GetAction 0x4afa30): 0x4019 (c_nobuild)
  where the point is shrouded or the station does not fit. opensa2 checks
  the fit only.
- **Transport**: 0x400d (c_notransport), see commands.md.
