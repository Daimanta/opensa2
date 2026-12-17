# Station construction visuals (BuildingEffect)

A station under construction is not drawn whole: it appears face by face
as it is built, with sparks running along the newly added edges.

## Reveal

- `ConstructionObject::Render` (0x4a3790) draws nothing; the effect is
  the `BuildingEffect` class, one `Info` per object being built.
- `InitializeConstructionInfo` (0x46a1d0) counts the instance's faces
  (`ST3D_Instance::CountTotalFaces`) into `Info+0xc8` and copies the
  object class's welding settings.
- `UpdateConstruction` (0x469cc0) / `UpdateDeconstruction` (0x46a2f0):
  faces shown = progress / total x face count (`Info+0xcc`). Faces
  newly shown get welding edges (`AddNewWeldingEdges` 0x46a380).
- `Render` (0x469660) selects LOD 0 and calls
  `ST3D_Instance::SetRenderFaceLimit(Info+0xcc)`: only the first faces,
  in mesh order, are drawn.

Face order (ST3D_Node::CountFacesRecursive 0x639980, ST3D_Mesh 0x633750,
GetNthFaceInformation 0x633b60, VertexLighting_Group::RenderFacesPartial
0x6457e0 with the global `sm_faces_remaining`): a node's own faces
(lighting groups in order, faces in order), then its children through
the first-child (+0x1c) / next-sibling (+0x20) list. The ST3D_Node
constructor (0x638610, also AddChild 0x638760) puts a new node at the
front of its parent's list, so children are visited in reverse of their
order in the SOD file.

opensa2: `model.treeOrder` gives that order and `model.build` emits mesh
batches in it. `render.Light.face_limit` limits a model draw to its first faces
in index-buffer order. mapview sets it from `Entity.construction` for stations under
construction, and hides their sprites and emitters until complete.

## Welding sparks

- `AddNewWeldingEdges` walks the new faces (`GetNthFaceInformation`),
  takes an edge of each face in world space and adds it to a set keyed
  by the vertex pair, so a shared edge gets one spark.
- `Simulate` (0x469490): each edge's position along it grows by
  dt x `weldingSpeed`; at 1 the edge is removed.
- `Render` draws the welding sprite at start + (end - start) x t with
  `DrawScaled3D`, scale `weldingRadius`.

ODF keys (GameObjectClass ctor 0x4cc480; defaults from 0x4cc220):

| key | offset | default |
| --- | --- | --- |
| `weldingSpriteName` | +0x9c | xspark |
| `weldingSpeed` | +0xbc | 1 |
| `weldingAnimSpeed` | +0xc0 | 4 |
| `weldingRadius` | +0xc4 | 1 |

opensa2: `types.Welding`; mapview `drawWelds`. Our edge is the face's
first two corners; the original picks the pair by comparing vertex
indices (details not checked). Sparks are capped at 256 new faces per
frame.

## Deconstruction

Craft::BeginRecycle (0x4c6402) calls StartDeconstruction (0x469b00);
UpdateDeconstruction (0x46a2f0) sets the shown faces to time left / total
time x the face count, so the object comes apart in reverse model
order, ships at their yard as well as stations. opensa2: mapview
`visibleFaces` with `World.recycleRemaining` (the deconstruction time is
DECONSTRUCT_PERCENT_TIME of the build time); faces that go get sparks
too.

## Worker bees

Construction ships (ConstructionRigClass, ctor 0x4a8130, defaults
0x4a8070) send out worker bees (WorkerBee 0x475840-0x475e60 on top of
BeeColony 0x467db0-0x468de0) while they build:

| key | offset | default |
| --- | --- | --- |
| `numberOfWorkerBees` | +0x490 | 6 |
| `workerBeeName` (bee model) | +0x494 | fbee |
| `animateBees` | +0x4bc | |
| `workerBeeHardpoints` | +0x498 | |
| `weldingBeamSprite` | +0x4a8 | phaser |
| `weldingBeamWidth` | +0x4ac | 1 |
| `timeUntilTakeoff` / `timeUntilClosure` | +0x4b0 / +0x4b4 | 1 |
| `timeWelding` | +0x4b8 | |

CreateBees makes one bee per count at the rig's WorkerBeeLocation
hardpoints; FindWeldSpot asks BuildingEffect::GetRandomWeldLocation
(0x46a150) for a random world point on the faces shown so far (at
least the first 10; ST3D_Instance::GetRandomWorldLocation). Bees move
at 80 (DetermineBeePosition 0x468590) and stay 10 beyond the target's
bounding sphere (ConstrainLocation).

opensa2: mapview `drawBees` (visual only): bees leave from the
hardpoints, hover just off a random face centre of the built part,
draw the beam for `timeWelding` seconds, pick the next spot and fly
home when the station is done. Not done: the take-off and door timings,
ConstrainLocation's sphere, bee orientation and animation.

## Not done


## Species 8472: embryos and the mothership

- The mothership (`builder_ship = 1`, classLabel starbase) builds its
  items (the embryos) like a shipyard, while it is a ship.
- The embryos (classLabel `evolver`, EvolverClass 0x4a8540) build in
  place: Evolver::StartBuild (0x4b0eb0) starts Producer::StartBuild and
  adds the embryo to the path planners (it holds its place).
  Evolver::FinishBuild (0x4b0fd0) makes the item at the embryo's
  transform with pitch and roll cleared, plays cocoon.wav, gives it the
  embryo's name (SetCraftName), and removes the embryo
  (DebriefingData::DestroyShip type 1). CancelBuild plays cocoon.wav and
  frees the place again.
- opensa2: an embryo takes one item; it stops and stays put while it
  grows, then the new ship or station takes its place.
- **Voices.** StartBuild, FinishBuild and CancelBuild have ComputerVoice
  say topics 0x5b, 0x5c and 0x5d about the embryo: ShipUpgradeBegin,
  ShipUpgradeComplete, ShipUpgradeCancelled (ComputerVoice::s_eventName
  at 0x6f5108). cocoon.wav is an AudioSound3DEntity at the embryo.
- **The cocoon.** The Evolver constructor loads `8472_cocoon.sod` once
  (0x73fccc). mStartConstructionEffect (0x4b04f0) makes a CocoonInstance
  of it. mUpdateConstructionEffect (0x4b0a10) gets t = time built /
  build time (+0x2b0):
  - t < 1/3: a = 3t is the instance's +0x98, which
    CocoonInstance::ComputeFadeOut (0x4b1320) multiplies into its fade
    (fading in); the box is the embryo's model box and the factor
    1 + 0.8a.
  - after: +0x98 is 1; u = (t − 1/3) × 1.5, k = sin²(u π/2); the box goes
    from the embryo's model box to the item's (its class +0x1dc) by k; the
    factor is 1.8. The shot director radius (+0x2b8) follows the same
    way.
  - The cocoon is scaled per axis to box size / cocoon size × factor
    (SetScaleEffect type 2) and centred on the box in the embryo's frame.
- **Drawing.** Evolver::RenderInternal (0x4b1170) draws the cocoon, and
  the embryo itself only while t ≤ 1/3.
- **Bursting.** Remove, Cancel and Stop (0x4b0770-0x4b0970) call
  ST3D_Instance::Fragment (0x62eb20) on the cocoon with the embryo's
  colour, which the ST3D_ChunkManager (0x61aa50) breaks into flying
  pieces (see effects.md, Chunks). Craft::Explode uses the same.

## Paying for builds

- **Queue.** Producer::PushBuildQueueItem takes any item the tech tree
  allows; nothing is paid. Producer::Simulate (0x4b7840) calls StartBuild
  while the queue has an item and nothing is building.
- **StartBuild (0x4b8180)** checks the item's costs for the team in this
  order and, at the first shortfall, has ComputerVoice say it and
  returns false: dilithium (topic 9, InsufficientDilithium), officer
  vacancies (the race's insufficient-officers event,
  Race::GetInsufficentOfficerEventId), crew (10, InsufficientCrew), then
  topics 0x36, 0x37, 0x38 (InsufficientLatinum, InsufficientMetal,
  InsufficientBiomatter). Otherwise it takes the resources (Add* with
  minus the cost, EnlistOfficers) and starts the build time.
  opensa2 retries a waiting build every tick. It announces each missing
  resource once per queued item (Entity.shortfall_item / shortfall_said),
  not on every retry.
- **Construction ships.** ConstructionRig::StartBuild (0x4afbc0) runs when
  the ship reaches the site: Producer::StartBuild, and on failure
  PopBuildQueueItem, so the order is dropped.
- **Announcements.** ComputerVoice::Say triggers the events.dat event
  (GameEvent::TriggerEvent 0x479880): not again before its
  TriggerInterval (default 1 s, set in GameEvent::ReadList) has
  passed; it plays the race's sound and adds the
  event's Text to the ChatDisplay.
- **ChatDisplay (Render 0x51d3c0, Add 0x51d260).** Up to 10 lines from
  (10, 150), DEFAULT_CHAT_TEXT_HEIGHT (15) apart, green by default, each
  removed SCROLL_INTERVAL (5000 ms) after it was added.

## Leaving the shipyard (Producer::FinishBuild 0x4b8f50, OutputQueueManager)

- **Where it appears.** Producer::GetConstructionMatrix (0x4b9170): the
  world transform of the `buildHardpoint` node (ProducerClass; default
  hp01). Without one Producer::InitializeGeometry (0x4b7630) makes a
  "buildhp" node 1.5 x the class radius out along +z. The craft is made
  with that matrix, so it faces the node's +z.
- **Output queue** (Shipyard +0x2b4, built in Shipyard::InitializeGeometry
  0x4bb2c0 with the build point as an offset). OutputQueueManager::
  Simulate (0x53a200), per craft: in stage 1 the exit point is the build
  point + the craft's forward x 1.1 x (its radius + the shipyard's);
  while that is still ahead the craft is pushed straight on at 2.5 x its
  speed. Past it, stage 2: mOutputCraft (0x53a500) gives it the
  shipyard's rally point (command 0x21).
- **Repair** (same function): `repairHardpoint` (default a "repairhp"
  node), `repairFacility` / `decommissionFacility`, `repairSide`; an
  OrientedQueueManager (RepairQueueManager) lines ships up at the repair
  point and a second output queue lets them out.

## Repair dock (RepairQueueManager, an OrientedQueueManager)

- **Dock.** OrientedQueueManager(owner, repair point, its +z, repairSide)
  (0x538f60). The entry point starts at the repair point and steps back
  along -z by 25 until it is outside the owner's bounding radius.
- **Line.** OrientedQueueManager::add (0x539210): each ship adds twice its
  radius to the line, which runs back from the entry point;
  mGetSafeQueuePosition (0x5393b0) and `repairSide` move places clear of
  the station (opensa2: to the side when the line would run into it,
  then out of the radius).
- **Into line** (OrientedQueueManager::Simulate 0x53b180, stage 1): a ship
  joining gets a cubic Hermite curve (SetSplineCoeff 0x539ae0,
  Cubic3DSplineSegment::SetHermiteCoefficients 0x5323f0: c0 = p0, c1 =
  t0, c2 = 3(p1 - p0) - 2 t0 - t1, c3 = 2(p0 - p1) + t0 + t1) from where
  it is, tangent its forward x 0.4 x the distance, to its place at the
  end of the line, tangent the line's way x the same. Each frame the
  curve parameter moves on by the smaller of 2.5 x speed x dt / |p'(t)|
  and what keeps the turn rate at 0.72 rad/s (|p' x p''| / |p'|^2); the
  ship is placed on the curve facing along p'.
- **In line** (stage 2): a ship whose place ahead is free slides straight
  on along its forward at 2.5 x its speed. The ship at the head is
  repaired there (RepairQueueManager::Activate 0x53a6e0 ->
  Craft::DryDockRepairShip), then leaves through the repair output queue:
  straight on at 2.5 x its speed until 1.1 x both radii past the repair
  point.
- Which facility (Shipyard::GetFastestRepairFacility 0x4bba50, from
  CraftProcess::Repair): of the team's own facilities with
  `repairFacility` (not allies', not derelict), the lowest (centre
  distance - both bounding radii) / the ship's speed + 5 s x the ships in
  its repair queue.
- **repairSide** (int, ShipyardClass +0x4a0, the queue's +0x24): for a
  craft facility that is not a starbase, mGetSafeQueuePosition (0x5393b0)
  keeps the line straight back from the entry point and adds
  mGetObjectSpaceCraftOffset (0x539680): with bit 2 the waiting ship's
  bounding box min x, with bit 1 its max x, along (-dir.z, 0, dir.x) of
  the way in; 0 adds nothing. Starbases take another path (a search for
  a clear place, not worked out).
- opensa2: a ship joins the line once within 4 x its radius (at least
  150) of its place; the line runs straight back, each ship moved by its
  radius to the `repairSide` side (World.repairSideOffset), and a place
  inside the facility is pushed out of it.

## Unloading line (MiningQueueManager, an OrientedQueueManager)

- ResourceTransferInterface::Init (0x4d6aa0), called from
  MiningStation::InitializeGeometry (0x4b4400) with the class's
  `dockingHardpoint` (MiningStationClass +0x4a0, exe default "dock") and
  from Starbase::InitializeGeometry (0x4bda00) with StarbaseClass +0x4c8
  (default: its build hardpoint): the node's world transform gives the
  queue's position (row 3) and direction (row 2, +z); a MiningQueueManager
  (oriented, side 0) and a MiningOutputQueueManager (offset 30) there.
- Freighters join the line like repair ships (curve into place, slide up).
  MiningQueueManager::Activate (0x53a8f0) runs the head's
  ResourceTransferInterface::SimDock (0x4d6e60) each frame: same team and
  the station not derelict, cargo of a kind it takes (rate > 0) and some
  left: ResourceTransferData::TransferResources and stay; else done. A
  trading station's own SimDock handles cargo ships.
- Done: off the line into the output queue; out straight on, then
  MiningOutputQueueManager::mOutputCraft (0x53a550) gives a freighter the
  mine command (AiCommand 0x15) for its mining resource, a cargo ship at a
  trading station the rally command (0x21), anything else stop (3).
- opensa2: the same code as the repair line (one line per station and
  kind), unloading at its head, then out and back to its moon.

## Through a wormhole (WormholeQueueManager, WormholeExitQueueManager)

- Wormhole::InitializeGeometry (0x4a6300..): a WormholeQueueManager
  (SplineQueueManager, +0x188) and a WormholeExitQueueManager (+0x18c,
  flag +0x24 set: runs its curve backwards).
- GetEntryLocation (0x53aa10): twice both bounding radii out from the
  centre towards the ship, at half its height difference; the ship's own
  place if it is closer than that.
- Simulate (0x53ac80): stage 1 moves along a Hermite curve into the
  centre (tangents half the distance, SetSplineCoeff 0x539cb0); then
  Activate (0x53ab40) takes it off the queue and calls
  Wormhole::TransportCraft (0x4a7160); the exit queue runs a curve out of
  the partner's centre.
- Near the centre the ship is faster and stretched: with d^2 its squared
  distance, within `SpeedEffectRange` (exe default 50) the speed factor is
  d^2 (1 - `MaxSpeedFactor`) / range^2 + `MaxSpeedFactor` (default 4;
  WormholeClass +0x20c, +0x210), within `ScaleEffectRange` (default 50)
  the scale s = d^2 (1 - `MaxScaleFactor`) / range^2 + `MaxScaleFactor`
  (default 2.5; +0x214..+0x21c), applied as SetScaleEffect (1/s, 1/s, s):
  long and thin.
- opensa2: as above; the base speed along the curve is the ship's
  impulse speed (the original's step from the curve's length is not
  decoded exactly).
