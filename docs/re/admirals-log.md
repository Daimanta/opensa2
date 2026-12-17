# The Admiral's Log

The game's end-of-game statistics ("debriefing"). Addresses are in the
GOG / CD Armada2.exe (the same build).

## When it shows

- Program::GameDoOne closes the game (GameClose), then calls
  do_admirals_log (0x607550), which sets g_shellMode 0x1b. DispatchDialog
  opens do_admiralsLog (0x5e2290 → AdmiralsLogDlgProc 0x5e22c0).
- This happens after every game the script ends, won or lost, campaign
  missions included. Only when the log is closed does the shell move on:
  to the next mission (a won campaign mission) or back to the menus.
- The escape menu can also open it during a game.

## The data (DebriefingData)

- **Made before the map loads** (Program::GameOpenPreLoad →
  DebriefingData::DebriefingData(GameSetup) 0x5f0210).
  - One DebriefingDataTeam per game player (GameSetup::isGamePlayer and
    isFleetCaptain), indexed by start location.
  - One per map slot that is neither "empty" nor "player" (the computer
    teams).
- **AddDataUsed(stat, team, value)** (0x5f1710) adds to one of 21 values
  per team (teams 0–9). For stats 0x13 and 0x14 it keeps the largest
  value given. The stats, from the callers and from the screens that read
  them:

  | n | stat | where |
  |---|------|-------|
  | 0, 2, 4, 6 | dilithium, metal, latinum, biomatter gathered | ResourceTransferData::TransferResources (freighters unloading); MiningBeam::MineResources (metal) |
  | 1, 3, 5, 7 | the same, spent | Producer::FinishBuild, ResearchStation::FinishBuild |
  | 8 | crew enlisted | Team::AddCrew |
  | 9 | crew assigned | FinishBuild |
  | 0xa | crew killed | Craft::KillCrew |
  | 0xb | trade profit | CargoShip::UnloadCargo |
  | 0xc–0xf | dilithium bought / sold, metal bought / sold | TradingStation::BuyResource / SellResource |
  | 0x10 | research | ResearchStation::CreatePod |
  | 0x11 | planets colonized | DebriefingData::SetColonized |
  | 0x12 | planets lost | Planet::NeutralizePlanet; BoardingParty::mTakePossession when the target is a planet |
  | 0x13 | most planets held | SetColonized, ChangeShipTeam |
  | 0x14 | most crafts held | Craft::Init, ChangeShipTeam |

- **Per craft**, Craft::Init calls CreateShip (0x5f17e0), which keeps a
  CraftData record: class, team, stardates, killer, renames and fleets.
  - Planets are skipped.
  - The map's own crafts count too, since the data exists before the map
    loads.
  - Craft::DestroyShip records the loss and the killer.
  - ChangeShipTeam records captures.
- **When the log opens**, FillInLogData (0x5f1e90) turns the records into
  the Build, Ships and Tally lists and the battles.
  - The Tally groups crafts by the class's ship class: CraftClass+0x430,
    the ODF `shipClass` matched against stringToShipClass (assault,
    battleship, cruiser, destroyer, frigate, scout, cargo, colony,
    construction, mining, repair, special, station).
  - Stations are 12. Unknown names are scout.
  - Each group sums built, lost, kills and destroyed.

## Layout (odf/other/AdmiralsLog.odf)

- **Background and frames.**
  - adLogBG is drawn behind everything.
  - The current screen's frame (`background_<n>`, 630×512) sits at
    dialogWinRect (170, 60).
- **Tabs.** Eight tabs start at tabRect1 and sit side by side
  (betweenTabSpace). The chosen one uses `tabBmpH_<n>`. Their names are
  ADLOG_<SCORE…TALLY>_TAB.
- **Fonts and colours.**
  - The button font is Impact, height 16, weight 500, in buttonTextColor.
  - The labels use the default font ("bkant") at BUTTON_TEXT_SIZE.
- **Player buttons** (DrawPlayerButton 0x5e9510).
  - They start at playerButtonRect1 and are interPlayerHeight apart.
  - The text is the name (first 15 characters), a new line, then the
    relation seen from the local player (GetTeamStatusString:
    ADLOG_ALLY / NEUTRAL / ENEMY_LABEL, or nothing).
  - The winner gets three spaces and ADLOG_WINNER_LABEL.
  - The text sits at (8, 5) in the button font.
  - The race logo (`<race>RaceIcon`, 26×26) sits at (95, 11), blitted
    with MERGECOPY through the player's brush, i.e. tinted by the
    player's colour.
- **Save to text and Done.** saveBmp and doneBmp at their rects, labelled
  ADLOG_SAVE and ADLOG_DONE.
- **Score, Military and Economy screens** (InitStaticScreen 0x5f64a0).
  - **Headers.** The headers come from label.map admiral_log
    (g_headerText). They sit at the screen's header rects in
    generalTextColor.
  - **Rows.** One row per player, in the player's colour (GetPlayerColor:
    the team's minimap colour, Team+0x14). A row is 48 high, rows are
    betweenPlayerSpace apart, and the first starts below the first
    header.
  - **Cell rects.** A cell takes its x and width from its column's
    header rect.
  - **Text placement.** The Score screen centres one line (0x125). The
    others centre lines from the top (0x111).

## The texts and scores (CreateStaticLogText)

- **Line order.** Lines are "label value". The labels are the
  ADLOG_MILITARY_* / ADLOG_RESOURCE_* / ADLOG_CREW_* strings.
- **Military.** Weights come from ADLOG_CFG.h. Each part is rounded to
  whole points (m_score).
  - Ships (tally of classes other than station): Killed, Lost, Ratio
    (kills / lost, "%.2f", 0 without losses), Built, Max (stat 0x14).
    Score: built × cfgShipsBuilt + lost × cfgShipsLost + kills ×
    cfgShipsKilled.
  - Stations: Killed, Built, Lost, with the cfgStations* weights.
  - Planets: Colonized (0x11), Lost (0x12), Max (0x13). Score:
    colonized × cfgPlanetsColonized + lost × cfgPlanetsLost.
- **Economy.**
  - Dilithium: Gathered, Spent, Bought, Sold.
  - Latinum: Gathered, Spent.
  - Metal: Gathered, Spent, Bought, Sold.
  - Crew: Enlisted, Assigned, Killed. The crew counts score nothing.
  - Trade: Trade Profit × cfgTradeProfit.
  - Species 8472 shows "-" for dilithium and latinum, and biomatter
    (Converted, Spent) in the metal column.
  - Each column is weighted by its cfg* values.
- **Score.**
  - Game points: cfgWINNERS_BONUS (RTS_CFG.h, 5000) for a winner.
  - Military and Economy: their m_score.
  - Science: research × 100.
  - Total: the sum.
- **Winner.** AiMission::DoEndOfMission sets the winner
  (DebriefingData::SetWinner).

## From screenshots of the original (fed01, won)

- **Cells.** A cell's lines are joined by spaces and word-wrapped to the
  cell (DT_WORDBREAK): "Killed: 0 Lost: 0 / Ratio: 0.00 Built: 7 /
  Max: 7".
  - Military uses a regular face, about 20 px per line.
  - Economy uses a smaller bold face, about 12 px per line.
  - Score shows one number, centred in the 48-high row.
- **Headers.** They sit at the top of their rects, not centred.
  - Score, Military and Economy headers are upper case.
  - Battles and Tally headers are mixed case ("Battle Name", "Built").
- **Built counts.** The map's own crafts count as built. In fed01 the
  player has 7 ships and 2 stations; the Borg have 15 and 12.
- **Build.** One row per unit class, by its unit name ("Akira Class",
  "Starbase"). Columns: CLASS, 1st STARDATE (the header shows the game's
  start stardate, 54522.2; the rows show "+0.0", time since then),
  NUMBER BUILT and NUMBER LOST. There is a scroll bar.
- **Tally.** An effectiveness box at the top ("No effective Combat
  ships.", "No effective Combat Ships used against Player."). Below it, a
  row for every ship class, alphabetical (Assault … Station), with Built,
  Lost, Kills With and Destroyed.
- **Ships.** Filter buttons along the top (All, Assault, Battleship,
  Destroyer, Science, Other). Then, per ship:
  - its picture (ShipImages);
  - "USS Mathias (Akira Class)";
  - "54522.2    Commissioned (Player)".
- **Timeline.** A header line: "Relative Power of Armadas", then the
  battle icon "- Battle" and the planet icon "- Planet Colonization",
  in yellow. Below it, a stacked area chart of each player's share in
  their colours (white over green).
- **Battles.** Columns: Battle Name, Fleets Involved, Allied Ships,
  Enemy Ships, with a scroll bar.

## Step 2 details

- **Stardates.**
  - The game's start stardate is the map's (MapDetails →
    UpdateGameFromMapDetails): the f32 after the tech tree file name in
    the BZN header, e.g. 54522.2 in a2_fed01. Without it,
    cfgINITIAL_STARDATE applies.
  - Program::GameProcess adds cfgSTARDATE_PER_SECOND (RTS_CFG.h,
    0.01389) times the cycle's seconds to g_current_stardate every game
    cycle (StarDate::operator+=, an f32).
  - Near 54522 the f32 spacing is 1/256. A 0.1 s cycle adds 0.0014,
    less than half of that, so each sum rounds back and the stardate
    never moves. The original's saved logs show 54522.2 for every
    event, and the Build screen shows "+0.0" everywhere. opensa2 adds
    the same way (advanceStardate in src/frontend/adlog.zig).
- **Tally rows** (TallyScreenData, FillInData from BuildScreenData):
  - built (+4), lost (+8), kills made with the class (+0xc), and enemy
    crafts of the class destroyed (+0x10);
  - the Military screen's "Killed" sums +0x10, the enemies destroyed.
- **Effectiveness** (TallyScreenInfo::GetMostEffective 0x5ff2a0 and
  the three after it). Per unit type, EffectivenessData keeps the
  number built per team (+4) and the value destroyed per owner team and
  victim team (+0x28, 9 floats per team). GetCraftCost is dilithium +
  metal + latinum + biomatter (no crew).
  - The player's own types: the value it destroyed, over the cost ×
    the number built. Types with shipType "N" (CraftClass+0x42c, the
    first letter) and stations (CraftClass+0x20d) are left out, and so
    are types the player did not build.
    - The most effective is the highest rating, starting from -1.
    - The least effective is the lowest, starting from 100; 0 counts.
  - Used against the player: for each owner team that built the type,
    the value it destroyed of the player's, over the cost × the number
    that team built, summed. Only shipType "N" is left out, so stations
    count. Only ratings above 0 count.
  - On equal ratings the first type wins.
  - The texts are two lines each: "Most Effective Combat Ship Class:
    Galaxy Class", then an indented "Effectiveness Rating: 2.09".
  - Checked against a fed01 log: the Galaxy class destroyed 2 Spheres,
    a Detector and 5 Interceptors (835) for a cost of 400, which gives
    2.09. The Borg Energy Cannons (9 × 150) destroyed 2135 of the
    player's ships, which gives 1.58.
- **Ships screen.**
  - Filters (InFilterSet):
    - Assault: assault and cruiser;
    - Battleship;
    - Destroyer: destroyer and frigate;
    - Science: special;
    - Other: everything else.
  - The picture is `AdmiralsLog\ShipImages\<odf>.bmp`.
  - The history uses the ADM_* strings: Commissioned, Taken from, Defeated,
    Destroyed by, Decommissioned, Taken by. The ship's name is its
    craftNames entry.

## Step 3 details

- **Timeline** (DebriefingData::SaveCurrentStrength 0x5f2170, called
  from Simulate).
  - Every cfgTIMELINE_FREQ (2 s) it adds a snapshot per team: the summed
    GetCraftCost of the team's crafts.
  - At 1220 snapshots, ReduceTimelineSnaps halves them and the interval
    doubles.
  - TimelineScreenInfo::DoPaint draws, column by column across
    timeLineArea, each player's share of the total in the player's
    colour, stacked from the top in player order.
  - Battle and colonisation icons mark where a player was in a battle or
    colonised a planet.
  - Above the chart: the legend, ADLOG_TIMELINE_LABEL and the two icons
    with ADLOG_TIMELINE_BATTLE_ICON and ADLOG_TIMELINE_PLANET_ICON, in
    yellow.
- **Battles** (GameObject::registerTargetHit 0x4d1320).
  - When a craft is hit and has not joined a battle for 300 s, it and its
    attacker join the battle of the closest BattleLandmark.
  - Every planet is a landmark, named by the planet's name. With no
    planets, the landmark is the mission's name.
  - AddShipToBattle (0x5e4ad0) closes a landmark's battle after 300 s
    without hits. If no battle is running there, it starts a new one
    (BattleData with the stardate).
  - BattleScreenData writes:
    - the title: ADLOG_BATTLE_TITLE "The %d%s Battle of %s" with
      ADLOG_*_SUFFIX;
    - the stardates, joined by " - ";
    - the result (BattleScreenData 0x5e6730): the value (GetCraftCost)
      of the crafts each side lost. Sides less than 100 apart are a
      draw (ADLOG_BATTLE_DRAW). Otherwise the side that lost less wins
      (VICTORY or DEFEAT). In fed01 a Venture (55) against an Energy
      Cannon (150) is a draw, and a Venture against a Sphere (180) is a
      victory;
    - the fleets (createFleetText): per player with fleets in the
      battle, "Name:", then "<race> <n><suffix> Fleet" per control
      group ("Federation 2nd Fleet"), then a blank line;
    - the allied and enemy ships (createShipText): per player, "Name:",
      then each ship's name (its unit name when it has none), with
      ADLOG_SHIPS_LOST if it ended during the battle, and "     (unit
      name)" below it. The ships come from a map keyed by entity.
  - A ship counts as lost when it ended (destroyed, recycled, taken) on a
    stardate during the battle (IsDateDuringBattle). Since the stardate
    never moves, every craft that ended at any time is marked LOST in
    every battle it fought.
  - A battle still running at the end shows "54522.2 - " with no end.
  - Each planet is its own landmark. Two planets with the same name
    each count their own battles ("The 1st Battle of Voclus" twice).
  - The fleets come from control groups: cOverViewImp::mBindGroup and
    AddCraftToGroup call AddShipToFleet, which records "Entered Fleet n".
    opensa2 has no control groups yet, so the column stays empty.
- **Timeline icons** (WasInBattle, WasPlanetColonized). An icon goes at
  the first snapshot whose stardate falls in the battle, or is past the
  colonisation. Its left edge is at that column, and it is centred in
  the player's band. With the stardate standing still, every icon sits
  at the left edge, one per player band. The original's screenshot
  shows this.
- **Save to text.**
  - The game writes `%sAdmiralsLog_%s_(%04d_%02d_%02d)_(%02d_%02d).txt` in
    its AdmiralsLog folder (SaveToFile). opensa2 writes the same name
    under its own folder's AdmiralsLog.
  - The format, from a saved fed01 log:
    - CRLF line ends.
    - The sections come in this order: Score, Military, Economy,
      Battles, Ships, Build, Tally. The Timeline has none.
    - Each section starts with "\t\t-<tab name>-" and a blank line. It
      ends with 32 dashes and a blank line.
    - The Battles title asks for the key ADLOG_BATTLE_TAB, which the
      string table lacks, so the key itself is printed.
    - Each player starts with "----- <name>\t(<relation>)\t<race> -----".
      The local player is "(Ally)". Each player's block ends with a
      blank line.
  - Score, Military and Economy write one line per column: the header
    label, a tab, then the cell's parts joined by tabs ("SHIPS\tKilled:
    172\tLost: 39\t...").
  - Battles: "<title>\n<dates>\n<result>\t<fleets>\t<allied>\t<enemy>
    \t\n", with each cell as described above.
  - Ships: the ship's title, then "<stardate>\t<event>", with
    "\t(<unit>, <owner>)" after a named craft.
    - Events: Commissioned (Assembled for the Borg) (<owner>), Entered
      Fleet n, Defeated, Destroyed by, Recycled, and on capture a blank
      line then "Taken by <team>".
    - A captured craft is listed by both teams with the whole history.
    - An unnamed craft's title is " (Pulse Cannon)".
    - The order is by unit name, then by kills (fewest first), then by
      name.
  - Build: per unit type, "CLASS\t<unit>", "\t1st STARDATE\t+<since
    start>", "\tNUMBER BUILT\t<n>", "\tNUMBER LOST\t<n>", then "\t".
    The enemy types the player destroyed come first, none built, as
    "+-54522.2".
  - Tally: per class, "CLASS\t<Class>", then Built, Lost, Kills With
    and Destroyed lines. The player selected on screen gets
    alphabetical order, because the screen sorted that list in place.
    The others keep class order. The effectiveness lines are not saved.
  - "Salvaged by Ferengi" (ADM_SALVAGED) ends a craft the Ferengi towed
    away; see ferengi.md.
  - Not done in opensa2: a script-made craft's missing Commissioned line
    (the Enterprise-E in fed01).

## opensa2

- **Statistics.** armada.sim.debrief keeps the stats and the per-class
  tallies as the world runs. It also keeps a record per craft and team
  (CraftData) and the kills.
- **Data handover.** mapview.report hands the log and the teams over when
  a mission ends.
- **Screen.** src/frontend/adlog.zig draws the log:
  - all eight screens, the players, Save to text and Done;
  - the screens and Save to text were checked against a saved fed01
    log and screenshots of the original (see above).
