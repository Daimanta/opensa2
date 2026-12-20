# Settings in a game

How the original uses the player's profile (UserProfile, a
GameConfiguration at 0x76b5ac) once a game runs. The options screens are in
shell.md.

## Profile layout (GameConfiguration ctor 0x53da80)

| Offset | Setting | Default |
|---|---|---|
| +0x00 | difficulty (1 easy, 2 medium, 3 hard, 4 hardcore) | 2 |
| +0x04 | game speed, 1..6 | 3 |
| +0x08 | mouse scroll rate (float) | MOUSE_SCROLL_RATE |
| +0x0c | keyboard scroll rate (float) | KEYBOARD_SCROLL_RATE |
| +0x18 | mouse hold level | cfgMOUSE_HOLD_LEVEL |
| +0x1c, +0x20 | AI cost and build handicaps | 1.0 |
| +0x24 | interface mode (left click) | false |
| +0x28 + 4×category | volumes, 0..20 (+0x2c music, +0x30 voice, +0x34 effects, +0x38 buttons) | 20 |
| +0x3c | sound channels | 16 |
| +0x40 | unit speech | true |
| +0x41 | hardware sound | true |
| +0x44 | cinematic window | true |
| +0x48 | selection opacity (float) | 0.625 |

The options screens' slider positions map to these:

- Keyboard rate = slider + 1 (GameSettingsDlgProc).
- Mouse rate = slider / 10.
- Selection opacity = (slider + 4) / 16, so the default slider is 6.

## Where a game uses them

- **Game speed.** Program::GameProcess (0x483450) scales the frame time by
  getGameSpeedModifier (0x604700): speed × 1/3, or 1 while a cineractive
  runs (View_Record 2).
  - GameDoOne keeps the profile's speed in single player (TransportLocal,
    whose vtable +0x18 returns true). Instant Action takes the speed slider
    of its setup instead.
- **Volumes.** AudioSound::mGetCurrentVolume (0x45fa20) gives profile
  [+0x28 + 4×category] × 0.05, times the audio manager's fade.
  - Music: StartMusic.
  - Voice: AudioQueue::Play (speech) and Bink audio.
  - The sound options call AudioSound::UpdateVolume when a slider moves.
- **Unit speech.** +0x40 is only read and written by SoundSettingsDlgProc.
  No game code reads it, so the switch has no effect in the original.
- **Scrolling.** cOverViewImp::mCheckCameraPan (0x5244f0) multiplies the
  screen-edge push by the mouse rate (+0x08). The keyboard rate (+0x0c)
  takes the place of KEYBOARD_SCROLL_RATE.
- **Mouse hold level.** cOverViewImp's mouse state machine
  (mMouseProcessInput 0x526010, mMouseSendStateMessage 0x5262b0) has
  states for click, drag and hold per button, plus both buttons down.
  - Right hold (mMouseRightHold 0x5269d0) starts when units are selected
    (+0xb8, the selection count) and the press has lasted longer than
    +0x18 seconds. Its slider is (level − 0.15)/0.1.
  - A press that became a hold is not a click on release, so it gives no
    order.
  - On entering the hold, in palette mode 0 (the popup palette, profile
    +0x74; mode 1, the fixed button bar, is the default) the palette opens
    at the pointer.
  - The left hold state never starts (its test returns false).
- **Interface mode.** In left-click mode (+0x24):
  - Left (mNormalModeLeftClick 0x5227f0): with nothing selected, a click
    on an object selects it. Otherwise the cursor's command is given
    (select for own units, else the order).
  - Right (mNormalModeRightClick 0x5229a0) selects nothing.
  - The minimap (RadarComponent::Simulate 0x4e8a90) swaps its buttons:
    left orders and right moves the camera.
- **Selection opacity.** SelectionEffect::Render (0x599e80) multiplies the
  effect colour's RGB by +0x48.
- **Difficulty.** In single player only (transport vtable +0x18), and only
  for the user's team. GetDifficultySetting(false) (0x53c900) counts
  hardcore as hard.
  - Damage the user's craft take: Craft::DamageAlloc multiplies it by
    EASY_DAMAGE or HARD_DAMAGE (RTS_CFG.h).
  - The user's mining: MiningBeam::MineResources multiplies the rate by
    EASY_MINING_MODIFIER or HARD_MINING_MODIFIER.
  - AI special weapons: AI_Team::updateWeaponTimeModifier (0x41eac0) sets
    the AI's special weapon fire modifier from
    EASY/DEFAULT/HARD_SPECIAL_WEAPON_FIRE_MODIFIER.
  - Hard: CraftProcess::Init (0x42f780) sets two flags for some AI craft.
- **AI handicaps.** The *_AI_COST_HANDICAP and *_AI_SPEED_HANDICAP
  constants scale costs per AI team's own difficulty (Team +0x248,
  GameObjectClass::Get_Dilithium_Cost 0x4cddc0) in Instant Action and
  multiplayer. The profile's +0x1c/+0x20 feed SetupDefaultGame.
  Get_Dilithium_Cost: factor = getResourceCostSlider × the difficulty's
  COST_HANDICAP for an AI team (Team +0x24d) whose +0x248 is 3 easy, 4
  medium, 5 or 6 hard, unless g_game_type says it is a mission; then ×
  GetUnitCostModifier × the class cost, truncated. Get_Build_Time does the
  same with the build slider and SPEED_HANDICAP (no game type check).
  RTS_CFG.h sets 1.2/1.1 easy, 0.85/1.0 medium, 0.6/0.7 hard (compiled:
  1.2, 0.75, 0.5). opensa2 applies them to skirmish computer players
  (`skirmish.AiHandicap`).

## opensa2

- **Shell to mission.** The shell passes its Settings to mapview
  (`mapview.settings`) before a mission and again when the in-game Options
  close (`applySettings`). Volume sliders also take effect at once while
  the menu is open.
- **Applied:**
  - Game speed: a game only, not in cutscenes.
  - Music, voice and effects volumes. Voice covers the scripts'
    AudioMessage and unit responses.
  - Mouse and keyboard scroll speed.
  - Selection opacity: our selection colour is tuned at 0.625.
  - Difficulty: damage to and mining by team 1, with the RTS_CFG.h
    coefficients read at run time.
  - Mouse hold: a right press held past the level with units selected
    gives no order. opensa2 has no popup palette mode.
  - Left-click mode: in the main view and the minimap. A left click on
    one of the player's own units selects it.
- **Not yet:**
  - The AI special weapon modifier: our AI fires no special weapons.
  - Sound channels, gamma and detail.
- **Defaults.** The settings file now has a `version` line. Files without
  it held our earlier wrong defaults, keyboard scroll 0 and selection
  opacity 3. Those values become the game's defaults, 1 and 6.

## The 3D move cursor (Shift height)

cOverViewImp::mMainInput (0x521d90) keeps the move target ("where",
+0xa4) and a height (+0x2d8). While Shift is held and no mouse button is
down, the mouse ray is crossed with a vertical plane through the cursor
facing the camera (the camera's forward with y dropped); the crossing's
height, clamped to the map's height bounds (Terrain +0x4 / +0x10, set by
Terrain::SetProperMapHeightBounds 0x49be50: RTS_CFG SHIP_COMBAT_FLOOR /
SHIP_COMBAT_CEILING for missions; skirmish picks the SKINNY_, normal or
DEEP_SPACE_ pair by map depth; not the map header's heights), becomes the new height (x and
z stay). Otherwise the mouse ray is crossed with the horizontal plane at
the height chosen by RTS_CFG `cfgTACTICAL_WHERE_MODE` (stock 3: keep the
last height set with Shift; 2: the selected ships' mean height).
DrawHeightPost (0x593840) draws a line from the cursor down to the grid
plane, green above it and blue below (none at the plane).
