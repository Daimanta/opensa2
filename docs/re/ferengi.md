# Ferengi salvage ("Salvaged by Ferengi")

How the Ferengi take derelict ships off the map. Addresses are in the
GOG / CD Armada2.exe (the same build).

## Derelicts

- **Craft::CheckDerelict** (0x4c7790). A craft whose crew (+0x1c4)
  reaches 0 becomes derelict. It logs "%s[0x%x]: Derelict" and sets the
  flag Craft+0x1bf (ScriptInterface::IsDerelict reads it).
  - Its carrier, scanner range, shields and systems shut down.
  - A craft with +0x234 set is destroyed instead (vtable +0xf8,
    Craft::DestroyShip 0x4c96f0). +0x234 is its deconstruction effect,
    set by Craft::BeginRecycle (0x4c63c0) and cleared by EndRecycle: a
    ship losing its crew while being recycled blows up.
  - The owner keeps the craft but cannot control it. Players have said
    that enemies stop attacking it; the targeting code that does this is
    not traced.
- **AI::Send_Derelict_Distress_Call** (0x44d630) tells AI teams about
  their derelict.

## The Ferengi manager (AIFerengi, g_ferengiTraders)

- **Setup.** AI setup creates it (0x44b6b0); the constructor is at
  0x44ee10.
  - The interval (+0) is 15 s.
  - The countdown (+4) starts at 0, so the first pass runs at once.
  - The scavenger budget (+0xc) is 100 for the whole game. It only goes
    down.
  - Traders (+0x10) and stealing (+0x11) are both on. The scripts'
    FerengiCanTrade and FerengiCanSteal switch them.
- **AI::Process** calls ProcessFerengi (0x44eae0) every cycle, but only
  when GameSetup::isFerengiAllowed. Each time the countdown runs out (it
  goes down by the cycle's seconds), it resets to 15 s and:
  - runs mProcessTraders if trading is on (cargo ships for trading
    stations, zfercarg.odf);
  - runs mProcessMarauders if stealing is on (and Ferengi are allowed:
    CanMaraudersSteal).
- **mProcessMarauders** (0x44eb80) needs both of these:
  - no more than 20 SalvageProcesses in the whole game;
  - a budget left.
  - It counts the playing teams: teams 0–8 whose setup slot type
    (Team+0x248, from GameSetup 0x546670) is neither 0 nor 2. In fed01
    that is 2.
  - It counts the scavengers still on team 0.
  - If there are fewer scavengers than playing teams, it spends one
    budget point and builds `zferscav.odf` ("Ferengi Scavenger"). The
    new ship goes on team 0 at a random off-map spot (see below) and the
    mission gets it.
  - So scavengers come whether or not anything is derelict: about one
    per playing team waits off the map.
- **sPickRandomOffMapLocation** (0x44e980) picks one of the four sides
  at random:
  - 500 beyond the left or right edge, at a random z along the map;
  - 400 beyond the near or far edge, at a random x along the map.

## The scavenger (SalvageProcess, aiName "SalvageProcess")

- **The ship.** zferscav.odf builds on cruise1.odf.
  - It uses the zferengi SOD, scaled by 1.3, with a crew of 300 and 325
    health.
  - Its weapons are phasers (fc2phas), photons (fc1phot) and a tractor
    beam (gtracbm).
  - Init (0x440020) keeps:
    - its spawn point as home (+0xd0);
    - its tractor beam weapon (+0x1ac), the weapon tagged 'TRBM'.
  - Without isFerengiAllowed it removes itself.
- **Every cycle** (Do_Timestep 0x43fd10):
  - It clears GameObject+0x180, the flag that keeps an object on the
    map (`force_onto_map` in opensa2). It does this for itself and for
    the craft it is towing, so both may leave the map.
  - A captured scavenger (team ≠ 0) behaves like any other ship.
- **Finding work** (Stop 0x4400c0, while not towing). Every 5 s
  (Get_Time) it calls FindClosestDerelict (0x43ff60) with no distance
  limit. The closest craft (3D) must meet all of these:
  - derelict (+0x1bf);
  - not a station (CraftClass+0x20d);
  - its team in the game (Team+0x24d, set for every set-up team);
  - Craft+0x178 clear.
  - If one is found, the scavenger is ordered to attack it with the
    tractor beam (command 7).
- **On the way** (Special_Attack 0x43fdf0). It gives up and heads home
  (command 4 to home) if any of these happen:
  - the target is gone, no longer derelict, or held (+0x178);
  - the target is in a nebula that disables targeting;
  - its own health is below 25%;
  - Ferengi stealing is switched off.
  - If another scavenger already in tractor attack on the same target
    is closer, this one goes home too.
- **Towing.** Once the beam holds (weapon +0x2d), it goes home (command
  4).
  - The target's owner hears a computer voice line about it
    (ComputerVoice::Say topic 0x2f).
  - If it is told to go home a second time without having got there, it
    logs "Ferengi Marauder can't get home so we're moving it" and picks
    a new off-map spot as home.
- **Home** (within 50 of the home point, on x and z):
  - It lets go of the beam.
  - It gets its own health and crew back to full.
  - DebriefingData::DestroyShip(target, 7), where 7 is the salvage
    destruction type. That puts "Salvaged by Ferengi" (ADM_SALVAGED) in
    the Admiral's Log.
  - The target is removed (vtable +4).
  - Then it waits for the next derelict.

## The traders (mProcessTraders 0x44ec50, TraderProcess)

- **How many.** Each pass counts the team-0 traders (the craft flag
  0x80000000) and wants two per trading station on the map
  (tradingStationList, any team).
  - Missing ones are built from `zfercarg.odf` at random off-map spots
    (sPickRandomOffMapLocation).
  - Extra ones that are not busy are removed (vtable +0xf8).
- **Picking a station** (mTradingStationNeedsFerengi 0x4414a0). It takes
  the first trading station that meets all of these:
  - not derelict;
  - its race allows it (the flag at +0x491 of the station's
    team-related object);
  - now − TimeFerengiVisited exceeds cfgTSTATION_TIME_BETWEEN_FERENGI
    (60 s) plus a count at +0x220 × cfgKILL_FERENGI_TIME_ADD (5 s). The
    count is likely the Ferengi killed.
  - TimeFerengiVisited (0x4be690) is "now" while a live trader is
    assigned (+0x2c8), else the last visit time (+0x2c4, 0 at the
    start).
- **The run** (Stop 0x4412a0):
  - The station is marked as taken (+0x2c8 = the trader).
  - MakeCargo loads trade goods from that station's class at the
    trader's home point.
  - The trader is ordered to trade (command 0x24) with the station as its
    goal.
  - TradingStation::SimDock (0x4bdf50): when a team-0 ship finishes
    there, the station records the visit (+0x2c4 = now, +0x2c8 = 0).
  - Trade (0x4413e0) then sends it home (command 4). If the goal station
    is gone or derelict, it goes home with its goods.
- **Home** (within 100 on x and z): the cargo is dropped, and health and
  crew go back to full.
- **Do_Timestep** clears the keep-on-map flag (+0x180), as the
  scavenger's does.

## opensa2

src/sim/world.zig.

- **The manager** (`updateFerengi`). A pass every 15 s, the first at
  once. It sends a zferscav to `offMapPoint` while the scavengers still
  on team 0 are fewer than the active teams 1–8.
  - The limits match the game: a budget of 100 and at most 20 in the
    game.
  - `Ferengi.allowed` is on, as SetupDefaultGame sets it.
  - The scripts' FerengiCanSteal switches `can_steal`.
- **A scavenger** (`Entity.salvage`, `updateSalvage`). The states are
  the ones above: waiting, on the way, towing, home.
  - It flies in a straight line (`steer`), because the nav grid stops at
    the map's edge.
  - In tractor range (the hold special's range, else 200) it takes hold.
    The derelict then keeps its place relative to the scavenger.
  - At home `salvaged` removes the craft without an explosion. The log
    ends its record as `salvaged` (lost, nobody's kill), which shows as
    "Salvaged by Ferengi".
- **Derelicts.** `World.hostile` leaves crewless crafts alone. They can
  still be attacked on order.
- **The voice line.** When a scavenger takes hold of a derelict
  (SalvageProcess::Stop 0x440223, ComputerVoice::Say topic 0x2f), the
  topic's event is FerengiArrives (ComputerVoice::s_eventName). mapview
  plays it from events.dat when the derelict is the player's
  (`World.towed`).
- **The tractor beam.** The tractor ordnance (tracbm.odf) has a
  `shotGeometry`, the wtractor SOD, and a `radiusScale`.
  - The model runs 5 units down −z. mapview stretches it from the
    scavenger to the towed craft and widens it by radiusScale
    (`drawTractors`). How the game sizes it (`lengthScale`) is not
    traced.
- **Traders** (`processFerengiTraders`, `updateFerengiTrade`): two per
  trading station.
  - A trader idles at home until a station is due: no other trader on its
    way, and 60 s since the last visit.
  - It carries a full hold of trade goods (the ship's capacity) from home
    and unloads at the station's rate. The goods pay by the distance
    from home, as a cargo ship's do, and the station's team gets its
    percentTradeProfit share.
  - Then it goes home and is mended. The scripts' FerengiCanTrade
    switches it.
  - The kill delay (+0x220) and the race flag are not modelled.
