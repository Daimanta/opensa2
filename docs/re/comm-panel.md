# Button panel and comm panel (ButtonPanel, CommDisplay)

## Button panel (ButtonPanel 0x4fe5f0-0x4ff370)

PostLoad (0x4fe670) makes eight StandardButtons at `<name>ButtonArea`
within `buttonPanelArea`, each with the sprite `<name>_button`, the
border `bb_standard` and the GUI_BP_* tooltips. Their order and fields:
menu +0x2c, comm +0x30, idle +0x34, toggle +0x38, objectives +0x3c,
help +0x40, palette +0x44, more +0x48.

- **More** (ToggleShowMore 0x4ff120) flips +0x4c, which starts off. Off,
  Render (0x4fefe0) draws the background and the first row (idle,
  toggle, comm, objectives, more); on, it also draws the second row
  (palette, help, menu). There is no background behind the second row.
  The panel rectangle switches between two copies of `buttonPanelArea`
  (+0x50, +0x60), the second 50 lower at the bottom. The more button
  keeps its normal colour either way, and nothing else calls the toggle
  (no hotkey).
- PostLoad ends by disabling buttons:
  - Comm, when Transport::IsSinglePlayer (vtable +0x18) is true:
    campaign missions (TransportLocal). TransportLocalInstantAction
    says false.
  - Objectives otherwise, so in instant action and network games.
  - Objectives also when UserProfile +0x84 is set.
  - Idle, for an observer slot (slot type 2).

  opensa2 disables comm in missions and objectives in instant action.

The other buttons:
- **Menu** (OpenMenu 0x4ff080) calls do_escape, the in-game Options menu.
- **Toggle** (ToggleView 0x4ff0a0) is CameraManager::SwapCameras
  (0x4de380). It switches between gParabolicCamera (overhead) and
  gTacticalCamera. The tactical camera turns and zooms freely, at zoom
  1..20 x 100 units, starting at 10.
- **Idle** (IdleShip 0x4ff0b0) calls cOverViewImp::SelectNextIdleShip
  (0x5205f0) with type 4 and moves the camera to the craft it returns.
  The original sorts idle crafts into kinds (eIdleShipTypes) and skips
  `brecycle.odf`. opensa2 cycles through the player's crafts that can
  move and have no move, attack, job or duty.
- **Help** (ToggleHelp 0x4ff0f0) steps CursorInterface::m_tooltipState
  through 0..2. DoTooltip (0x505a80) and Render (0x505380) then show:
  - 0: the tooltip after tooltipDelay (0.5 s). From verboseTooltipDelay
    (3 s) on, the verbose tooltip in its place, at most 550 wide.
  - 1: the tooltip at the mouse, and the verbose one at once in a frame
    (mDrawFramingElement 0x505720). The text is 290 wide at
    `frameLocation`, in the race's tooltipFrame* pieces over a half-clear
    background.
  - 2: none.
- **Palette** (TogglePalette 0x4ff110) is PopupPaletteImp::
  NextPaletteMode (0x4fde90). It alternates the palette mode (+0x110,
  saved in the user profile) between two of SetPaletteMode's (0x4fbdd0)
  three:
  - 1: placement A, `popupPaletteXA/YA` with `staticPaletteWidthA`
    columns, growing up.
  - 0: the popup. It is `paletteWidth` columns wide, growing down from
    the mouse where Show put it. That happens on a new selection
    (Update) or the toggle_popup key, X (mProcessKeyboardInput).
  - 2: placement B (`popupPaletteXB/YB`, `staticPaletteWidthB`). Only
    the profile setting reaches it.

### Tooltip texts

- **Orders.** Their command ODF's `tooltip` and `verbose` strings
  (ControlButton::GetTooltip, CommandInfoClass::ButtonText).
- **Menu buttons.** GUI_CP_ORDER/BUILD/AI_MENU/TRADE_MENU/BACK _TOOLTIP
  and _VTOOLTIP. Formations use formation.odf.
- **Build items and special weapons.** ModeInfo::ButtonText (0x4e6ca0)
  writes "<tooltip><GUI_CP_TOOLTIP_SEPARATE> <hotkeyLabel>", then the
  cost: "( 150 d / 100 m / ... )". The verbose version (ButtonVerbose
  0x4e72b0) puts the unit's `verboseTooltip` between those two lines.
- **Markup.** The strings mark hotkeys as "^Attack <^A>". LocalizeHotkey-
  Tooltip (0x482300) only adapts the letter in <x> to the keyboard
  layout. ST3D_Font draws `^` as nothing and underlines the character
  after it (PrintSetString 0x62922a).

## Comm panel (CommDisplay 0x510af0-0x515c60)

The comm button (OpenComm 0x4ff090) shows the commDisplay. Its layout
keys are `comm*` in gui_glob16x12.cfg; its sprites are `comm_*` in
gui_global.spr.

### Bars (CommBar 0x50ea40-0x510620)

There is one bar per player slot at `commBarPlayer_<slot>`, holding:
- a name button (`commBarName*`);
- a chat toggle (`commBarChat*`);
- either a team label (`commBarTeam*`) or three stance buttons
  (`commBarEnemy*`, `commBarNeutral*`, `commBarAlly*`);
- a select toggle (`commBarSelect*`).

PlayerSelectCallback (0x510530) makes the bar's player the current one
(SetCurrentPlayer 0x514300), and the select toggle shows the check. An
indicator (`commIndicator*`) runs from the current bar to
`commIndicatorAnchor`.

The constructor (0x50ea40) chooses between the label and the buttons by
GameSetup::getRelationshipType (0x5464e0). That is 0 only for the
alliance game type (3) and 1 otherwise:
- **Team game (1):** the team label `<team + 1>`.
- **Alliance game (0):** the stance buttons. The button matching the
  local team's relation to the player is active (state 2). The other
  side's relation, when it differs, shows as the `_him` marker
  (UpdateAlliance 0x50f3a0).

The callbacks send actions 6, 7 and 8 (enemy, neutral, ally). These
reach ProcessAlliance (0x511410), which sets the local team's relation
only (Team::SetRelation 0x4971d0; 0 enemy, 1 neutral, 2 ally).

A computer player's chat toggle is disabled.

The default game (SetupDefaultGame 0x489680, used for instant action)
is type 2, so it is a team game.

### Allied victory

In a team game PostLoad (0x513a06) sets every team's allied victory
(+0x25c) on, and the toggle cannot be used. In an alliance game the
toggle (+0x9d) is usable and starts off.

GameTypeToTheDeath::CheckAll (0x47db20) ends the game when every two
teams still in are confirmed allies and both have allied victory on
(IsAlliedVictory 0x5156e0).

### Who can give (CanPlayerGiveToPlayer 0x515130)

Giving needs:
- two different slots, both of slot type 1 (human);
- on different start locations (teams);
- neither team has the other as an enemy (IsUnconfirmedEnemy 0x497230
  is relation 0), so neutral will do.

Units also need GameSetup::isAllowGive (the Give Units option).
Resources need isAllowInstantTrade (Trade set to instant). Without it
PostLoad disables the give, up and down buttons.

**opensa2 departure:** computer players (slot types 3-6, isComputer
0x544430) can give and be given to. Otherwise a single-player game
could never give at all. World.mayGive has the remaining rules.

### Resources (TransferDetails, constructor 0x512130)

| resource | start | min | max | step | action |
| --- | --- | --- | --- | --- | --- |
| dilithium | 1000 | 100 | 10000 | 100 | 1 |
| metal | 500 | 100 | 5000 | 100 | 2 |
| latinum | 100 | 10 | 1000 | 10 | 3 |
| crew | 100 | 10 | 1000 | 10 | 4 |
| biomatter | 1000 | 100 | 10000 | 100 | 5 |

The up and down buttons (0x5154f0, 0x515520) step the amount within
[min, max]. A row exists only for a resource the local race holds:
- Species 8472 (race 5) holds only biomatter.
- The Borg (race 1) hold no latinum.

ProcessGiveResource (0x510af0) takes min(amount, what the giver has)
and gives nothing at 0 or below. Then:
- **Biomatter to a race without it:** the taker gets a quarter as much
  metal and a quarter as much dilithium.
- **Crew or metal to a race without it that holds biomatter:** the taker
  gets half as much biomatter.
- **Anything else:** handed over only if both races hold it.

AnnounceResourceGiven (0x510e30) puts this line in the chat:
GUI_POP_COMM_MSG_GAVE, the amount, the resource's `..._TO` string, the
taker's name and GUI_CP_SENTENCE_END.

### Units (GiveUnitsCallback 0x515260, ActionReceived 0x511be0)

The selected objects go to the current player (GameObject::SetTeam,
then +0xf4 is set to the taker). The exceptions:
- objects of another team, or dying (+0x113);
- starbases (CraftClass +0x20d `is_starbase`);
- anything that builds (a Producer).

The giver's chat gets GUI_POP_COMM_MSG_UNITS and the taker's name. In
opensa2 the given crafts also drop their orders, groups and fleets.

### Other parts

- **First bar.** PostLoad (0x513ae6) starts on the local player's own
  bar.
- **Toggles.** The allied victory and latency toggles are created only
  when Transport::IsInstantAction (vtable +0x10) is false. In instant
  action only their labels show.
- **Chat** to all, allies, enemies or one player (actions via the
  transport) needs a network game.
- **Latency** (action 10) also needs a network game.
- **OK** (`commOkay*`) hides the panel.
- opensa2 draws these disabled in instant action, except OK.
