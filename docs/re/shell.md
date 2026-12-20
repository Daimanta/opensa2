# Shell screens

## Credits (Show_Credits 0x5913a0, Credits3D 0x591750)

- **Scene.** A Credits3D window with:
  - the background box `mbgblue.sod`;
  - a white directional light;
  - the logo sprites of `gui_credits.spr` (database "creditsDB");
  - a text sequence read from `credits.txt` in the install folder.
- **Background (DrawBackground 0x591d20).** Each frame it multiplies the
  box's matrix by a rotation of `dt × 0.01` rad about x, y and z.
- **Logos (UpdateLoop 0x592050).** They are drawn with DrawScaled2D on the
  1600×1200 2D screen (cfgSCREEN_WIDTH/HEIGHT in RTS_CFG.h). Each is 128
  units square, 10 units from the edges:
  - MDSLogo top left;
  - ATVILogo top right;
  - BINKLogo bottom left;
  - GAMESPYLogo bottom right.
- **Skip hint.** `GUI_CREDITSSCREEN_SKIP`, in the default font, white. It
  is centred across the screen, in a band one line high whose top is two
  lines above the bottom.
- **Keys (Credits3D__WindowProc 0x592550).**
  - Escape leaves.
  - Space calls TextSequence::Advance, which drops the page shown and
    starts the next one at once.
  - Pause toggles pausing.
  - Clicks do nothing.
- **Afterwards.** The shell redraws the black background and returns to the
  menu (`g_shellMode = 1`). The shell music is not touched.

### Text sequences (ST3D_TextSequence_Parser 0x641d60)

Lines starting with a command set values for the pages that follow:

| Command | Effect | Default |
|---|---|---|
| `@colour=(r,g,b)` | text colour | white |
| `@font=n` | 1 g_pTitleFont, 2 g_pBigFont, other g_pDefaultFont | 2 |
| `@hold=s` | seconds the page is shown | 2.0 |
| `@loc=(x,y)` | centre of the text, 1600×1200 screen | (0,0) |
| `@cls` | ends the page | |

- **Text lines.** Any other line is appended to the page as it is; an empty
  line appends "\n". So in the file, text lines are separated by blank
  lines.
- **Page ends.** Besides `@cls`, a page also ends when its text would pass
  2000 characters, and at the end of the file.
- **Fonts.** The three MetaFonts are FontFinal4 sets of 10 (default),
  15 (title) and 24 (big) pixels at 800 wide, scaled with the screen width.
- **Drawing.** Text is drawn with justify 0x1a: centred both ways on
  `@loc`.

Timing (Render 0x641560), with t the time since the page started:

- **First page.** It starts 3 s after the sequence opens.
- **Fading.**
  - Fade in: alpha = t, up to 1.
  - After `hold + 1` s, alpha drops to 2/3 and falls linearly to 0 over
    2 s.
  - The page is removed 3 s after the fade starts.
- **Next page.** It starts 3 s after the previous one is removed. After the
  last page the sequence starts again from the first.
- **Colour.** The page colour is multiplied by alpha.

## Shell texts (read_text_label 0x4d9a30)

Button labels and titles come from `label.map` in the install. It is made of
sections `name { + key {text} ... }`, looked up by section and key
(TextLabelLookup).

## Options (do_escapeMenu 0x5cdd70, EscapeMenuDlgProc 0x5cddb0)

- **Opening.** The main menu's Options opens the in-game escape menu with
  lParam 1 (shell mode, stored in 0x7a6bcc).
- **Background.** `bitmaps\Backgrounds\OptionsBG.bmp`.
- **Title.** escape_menu/title, a TextLabel at (366, 47, 178×20): 20 pt,
  TITLE_COLOR white, left aligned.
- **Version.** A TextLabel at (0, 519, 800×10).
- **Buttons.** ShellButtons 399×30 at x 203 (bitmaps
  `SharedButtons\middleMedium{,_high,H}.bmp`). They are spread over
  y 144..434, with `gap = (290 − 30n)/(n+1)`, the first at `144 + gap`
  and each next one `gap + 30` lower. In shell mode n is 3: graphics,
  sound and game. "voice" is added when star_trek+0x2b is set, which
  looks like voice-over-network availability.
- **Previous.** graphics_settings/previous, Largeleft{,_high,H}.bmp 172×22
  at (5, 568).
- **In-game only.** Save, load, restart, abort, stats, tech tree, return
  and exit to Windows appear only when not in shell mode.
- **Transparency.** Bitmaps are drawn with magenta (255,0,255) transparent
  (0x7a3528).
- **Text.** sButtonTextColor 0xa6a19d (COLORREF), BUTTON_TEXT_SIZE 14;
  sStaticTextColor 0x6c6c6c.

### Sound settings (SoundSettingsDlgProc 0x5dce60)

- **Background.** `bitmaps\multiconnect\MULTIPLAYERCONNECTIONSCREEN.bmp`.
- **Title.** sound_settings/title at (145, 46, 178×20).
- **Volume sliders.** Labels are centred across the screen (h 16). The
  ShellScrollBars use STANDARD_SLIDER (`sliders\slider.bmp`, 183×14,
  16-pixel ends) at x (800 − 183)/2, with range 0..20:

  | Label (y) | Slider y | Profile field |
  |---|---|---|
  | music_volume (80) | 104 | +0x2c |
  | voice_volume (130) | 154 | +0x30 |
  | effects_volume (180) | 204 | +0x34 |
  | button_volume (230) | 254 | +0x38 |

- **ShellScrollBar.**
  - Clicking an end changes the value by one.
  - Clicking the bar sets `min + (x − left)/(width − 32 + 1) × (max − min)`.
  - Draw (0x5a6520) blits the bitmap, then draws a 4-pixel blue
    (0xff0000 COLORREF) line from the left end to the value, across the
    middle.
- **Buttons.** Each is 399×30 at x 200, under a label (h 28):

  | Label (y) | Button y | Shows | Profile field | Click |
  |---|---|---|---|---|
  | sound_channels (300) | 328 | the number | +0x3c | +4, past 32 back to 4 |
  | unit_speech (360) | 388 | on/off | +0x40 | toggles |
  | hardware (420) | 448 | on/off | +0x41 | toggles |

- **Previous Menu.** sound_settings/previous_menu, Largeleft at
  (5, 590 − 22). It calls GameConfiguration::SaveProfile.
- **Defaults (GameConfiguration ctor 0x53da80).** Volumes 20, 16 channels,
  unit speech and hardware on.

opensa2 keeps these in its own `save/opensa2.cfg` (key value lines), so the
original's Settings.prf is left alone.

### Label colours

The options labels are drawn in LIGHT_COLOR (COLORREF 0xbfff: orange
255,191,0), as confirmed by screenshots of the original. Titles are
TITLE_COLOR white; button text is sButtonTextColor.

### Game settings (GameSettingsDlgProc 0x5cf930)

- **Title.** game_settings/title at (145, 46). The background is
  OptionsBG.
- **Sliders.** STANDARD_SLIDER at x 208. The label of each is a TextLabel;
  `s16` means size 16 was set, otherwise the default (BUTTON_TEXT_SIZE 14,
  drawn larger).

  | Slider y | Label (x, y, w×h) | Range | Profile field |
  |---|---|---|---|
  | 159 | game_speed (175, 129, 240×16) s16 | 1..6 | +0x04 (int) |
  | 209 | mouse_scroll_speed (175, 179) s16 | 1..50 | 10 × +0x08 (float) |
  | 259 | keyboard_scroll_speed (175, 229) s16 | 0..20 | +0x0c − 1 |
  | 309 | mouse_hold_level (175, 279) | 0..10 | (+0x18 − 0.15)/0.1 |
  | 359 | ai_cost_handicap (208, 329, 183×16) | 0..AI_SLIDER_RANGE (20) | (+0x1c − AI_HANDICAP_BASE)/0.1 |
  | 409 | ai_build_handicap (208, 379, 183×16) | 0..20 | (+0x20 − base)/0.1 |

- **Hard/easy labels.** game_settings/hard (left aligned) and /easy (right
  aligned) at x 173, y 339 and 389. The game speed slider shows only
  outside network games.
- **AI_HANDICAP_BASE.** Only read, never written, so it is 0.0. The profile
  defaults are 1.0, which gives slider position 10.
- **Buttons.** Both are dlg2Button{,_high,H}.bmp, 106×29:
  - Difficulty: label game_difficulty at (475, 130, 170×28) s16; button at
    (500, 160). Its text is easy, medium, hard or hardcore, and a click
    steps to the next.
  - Interface mode: label interface_mode at (475, 200) s16; button at
    (500, 230). It shows left_click or right_click (profile +0x24,
    default right_click) and a click toggles it.
- **Previous.** game_settings/previous, leftButton{,_high,H}.bmp 150×22 at
  (5, 568).

### Graphics settings (GraphicsOptionsDlgProc 0x5d1540)

- **Title.** graphics_settings/title at (145, 46). The background is
  OptionsBG.
- **Labels.** TextLabels 260 wide: the left column at x 160, the right at
  x 440.
  - Size 20: display_settings and performance_settings (y 124), and
    hardware_vertex_processing (y 160).
  - Size 16, left column: display_mode 160, display_driver 210,
    gamma_label 260, selection_opacity_label 324.
  - Size 16, right column: bump_mapping 210, cinematic_window 260,
    asynchronous_cursor 310, ship_detail 360.
- **Drop-down lists.** ComboBoxes (middleMedium) 399×30 at (90, 176) for
  the display mode (ids 0x836) and at (90, 226) for the display driver
  (0x837).
- **Switches.** dlg2Button 106×29 at x 517, showing on/off: hardware vertex
  176, bump mapping 226, cinematic window 276, asynchronous cursor 326.
- **Sliders.** x = column centre − 91:

  | Slider | Position | Range | Profile field |
  |---|---|---|---|
  | gamma | (199, 276) | 0..10 | +0x80→+0x10 |
  | selection opacity | (199, 340) | 0..6 | from +0x48 |
  | ship detail | (479, 376) | 0..4 | +0x80→+0x40 |

- **Previous.** graphics_settings/previous, Largeleft at (5, 568).

## Single player menu (do_single 0x5dbd90, SingleDlgProc 0x5dbdc0)

- **Background.** `bitmaps\single\singleplay.bmp`.
- **Campaign buttons.** AnimButtons (flag −1: looping) for tutorial,
  federation, klingon and borg. Each is 320×220, at (28,20), (431,20),
  (28,350) and (431,350) (tables 0x6bb6b8 x, 0x6bb6c8 y, 0x6bb6d8 w,
  0x6bb6e8 h). Their videos are `bitmaps\single\{Tutorial,Federation,
  Klingon,Borg}.bik`. The `…Glow.bik` versions sit at the same places.
- **Hover (WM_MOUSEMOVE 0x5dca55).** Entering a campaign does BinkGoto on
  the glow video to the plain video's frame, and leaving does the
  reverse, so the two swap at the same frame.
- **Timer (0x5dc61e).** For the hovered, unlocked campaign the timer:
  - shows its race symbol (`{starfleet,fed,klingon,borg}symbol.bik`, 84×84
    at (358,244), played once; ResetBink when nothing is hovered);
  - shows its name, single_player/{tutorials, federation_campaign,
    klingon_campaign, borg_campaign}, a TextLabel at (200,332, 400×16):
    size 16, TITLE_COLOR.

  With nothing hovered the centre shows `center.bmp` (a ShellButton,
  150×110 at (323,241)).
- **Locked campaigns.** Klingon is covered by KLINGONGRAY.bmp and Borg by
  BORGGRAY.bmp (ShellButtons over their areas). This stays until
  g_shellSettings+0x10+i is set, i.e. the "complete" flag of the
  campaign before. Tutorial and Federation are always open.
- **Buttons.**
  - Previous Menu: single_player/previous_menu, Largeleft at (28,570).
    It returns to the main menu (g_shellMode 1).
  - Load Game: single_player/load_game, largeright 172×22 at (772−172,
    570). It sets g_shellMode 0x12.
- **Campaign click.** SetupMission → do_missionSelect.
- **Cheat.** Typing MODUSOPERANDI calls GiveAllMissions: every campaign
  complete, at its last mission. The dialog keeps the last 13 keys
  (MapVirtualKey, so letters count in either case) and compares them.
  opensa2: `Single.char`, `Progress.giveAll`.

### ShellSettings (g_shellSettings 0x7a89a0, save\shell.set)

- **Fields.**
  - +0x04: current campaign.
  - +0x08: highest campaign.
  - +0x0d[4]: mission reached per campaign.
  - +0x11[4]: complete flags.
  - +0x15[4]: mission counts.
  - +0x19…: player name.
- **File (Save 0x606010), 78 bytes without a GameSpy login.**
  - bytes 0..3: missions reached;
  - bytes 4..7: complete flags;
  - byte 8: 0; byte 9: ShellSettings+0; byte 10: 0;
  - byte 11: the current campaign; byte 12: 0;
  - byte 13: GameSpy login flag, followed when set by 64 + 64 + 128
    bytes;
  - then the 64-byte multiplayer name.

## Mission select (do_missionSelect 0x5d6d50, MissionSelectDlgProc 0x5d6d80)

- **Opening.** A click on an open campaign in the single player menu
  (SetupMission 0x5dcc00) opens it.
- **Window.** A dialog of 230×445 moved to (270, 60) of the game window,
  with background `bitmaps\MissionSelect\MissionSelectBG.bmp`.
- **Title.** mission_select/title, a TextLabel at (30, 15, 152×16),
  colour black.
- **Mission fields.** Ten ShellButtons of 173×17 at (29, 64 + 32k), font
  size 12, black text (sColorBlack). Normal is MissionField.bmp; over and
  down are MissionFieldH.bmp. The text is mission_select/<name>, where
  name comes from ShellSettings::m_filenames.
- **Hidden fields.** A field is hidden (vtable +0x44, HideButton
  0x5a4940) when k is past the campaign's mission reached (shell.set byte
  `campaign`). For the tutorials it is hidden only past the mission
  count, so every tutorial shows.
- **Selection.** A click selects a mission, which stays down
  (0x723cac / 0x7a89ac = k).
- **Buttons.**
  - OK: mission_select/ok_button, smallleft 104×22 at (8, 413). With a
    selection it ends the dialog with 1.
  - Cancel: mission_select/cancel_button, smallright at (222 − 104, 413).
- **Cheat.** LINUSISAD00D (last 12 keys) calls AdvanceOneMission: the
  current campaign reaches its next mission, or at its last one is marked
  complete. opensa2: `Single.char`, `Progress.advanceOne`.

### End of a mission

- **Result.** SucceedMission / FailMission end the mission after their
  delay: AiMission::DoEndOfMission (0x401810) sets
  RunState::s_runningState to 1 (won) or 0 (lost).
- **Progress (Program::GameClose → do_success_mission 0x6079d0).** On a
  win, and only if the mission played (0x7a89ac) is the campaign's
  mission reached, AdvanceOneMission (0x6065d0) runs:
  - at the campaign's last mission it sets the complete flag (opening
    the next campaign) and selects the first unfinished campaign;
  - otherwise it raises the mission reached and the selection by one.
- **Next.** Program::MainLoop saves shell.set. A complete campaign
  returns to the shell (g_shellMode 2); a changed selection loads that
  mission (m_filenames) at once; otherwise the shell comes back.
- **Loading a save.** BringUpToDate (0x606650) marks every campaign
  before the save's as reached and complete, and raises the save's
  campaign to at least its mission.
- **opensa2.** Progress.finish does the same; the next mission starts
  straight away (there is no debriefing yet). Leaving with Escape
  changes nothing.

### Where opensa2 keeps progress and settings

The game writes save\shell.set inside its install. opensa2 never writes
to the install; it uses its own folder (armada.userdata):
`%APPDATA%\opensa2` on Windows, else `$XDG_DATA_HOME/opensa2` or
`~/.local/share/opensa2`. It holds shell.set (same layout as the game's)
and opensa2.cfg. The first time there is no shell.set there, the game's
is copied: from Windows' VirtualStore
(`%LOCALAPPDATA%\VirtualStore\<install path without the drive>\save`),
where old programs' writes under Program Files end up, else from the
install's save folder.

### mshell.set (ShellSettings::Load 0x606290)

- **Format.** A text file in the install, read with fgets: one mission
  per line, named by its map file (with the `.bzn` extension).
- **Comments.** A line starting with `/` is a comment.
- **Campaigns.** A line starting with `-` ends a campaign, in the order
  tutorials, Federation, Klingon, Borg.
- **Limits.** At most ten names per campaign; the count goes to
  ShellSettings +0x15[c].
- **Our parser.** armada.campaign parses this and shell.set's progress
  bytes.

## Entering a mission (opensa2)

In the game, OK in mission select ends the dialog with 1, and SetupMission
then sets g_shellMode so that do_smain leaves the shell and loads the
mission.

opensa2 runs the mission in mapview, built in as a module, inside the same
window:

1. `mapview.embedded = true`.
2. `mapview.setup(..., .{ .mission_stem = name })` with the mshell.set
   mshell.set name without its `.bzn`, e.g. a2_fed01.
3. `mapview.onInit`; from then on opensa2 forwards frames and events.

Embedded, mapview leaves sokol-gfx and debug text to the host. Escape
(outside a cineractive) sets `mapview.finished` instead of quitting.
opensa2 then calls `mapview.onCleanup`, which closes the install it
opened, and returns to the single player menu. The shell's sound is shut
down while the mission runs, because mapview starts its own mixer.

## The in-game Options menu (Escape in a mission)

- **The dialog.** do_escapeMenu (0x5cdd70) opens EscapeMenuDlgProc
  (0x5cddb0) as a modal dialog. The game waits until it closes. The
  screen is black, with Backgrounds\OptionsBG.bmp over it.
- **Title and version.** The title is escape_menu "title", at (366, 47)
  in TITLE_COLOR. The version string (Version::ExternalStringLocalized,
  "1.1") sits at (0, 519), centred across 800. opensa2 leaves it out:
  it has its own version numbers.
- **The buttons.** They are middleMedium buttons at x 203, 399 × 30. The
  N buttons share y 72..508: the gap is (436 − 30N) / (N + 1), and the
  first sits at gap + 72. In a single player mission N is 10:
  - Graphics, Sound and Game Settings;
  - Load Game;
  - Save Game. When SaveGameEnabled is false it reads "Save Not
    Allowed" (no_save_game), in sColorDarkGrey 0x595959, and does
    nothing;
  - Restart Mission;
  - Abort Mission;
  - View Admiral's Log (stats);
  - Technology Tree;
  - Exit to Windows.
  - Return to Game is the LARGE_LEFT button (172 × 22) at (5, 568).
  - Multiplayer adds Voice Over Network Settings and leaves out Restart.
- **What they do:**
  - The settings buttons open the same pages as in the main menu.
  - Restart and Abort first ask in a Yes/No box (do_yesNo, YesNoDlgProc,
    the label.map sections restart_mission_popup and
    abort_mission_popup). The box:
    - is Dlg2ButtBG.bmp, 380 × 190, in the middle of the screen;
    - has "warning" in a TextLabel at (45, 4), 156 × 10, and "message"
      in one at (0, 21), 359 × 64, both white and centred both ways
      (TextLabel's default format 0x2125: DT_CENTER | DT_VCENTER |
      DT_SINGLELINE; YesNoDlgProc 0x5e1990);
    - has dlg2 buttons: "ok_button" at (26, 153), "cancel_button" at
      (250, 153).
  - Abort sets RunState 2, and the game ends. GameDoOne still shows the
    Admiral's Log: it skips the log only for g_shellMode 0x80 (Exit to
    Windows) and two Program flags.
  - View Admiral's Log opens do_admiralsLog over the menu.
- **opensa2.** src/frontend/options.zig has the `escape` page and the
  Yes/No box. main.zig stops calling mapview while the menu or a log is
  open. Load Game and Technology Tree only show a "not implemented"
  message. Save shows "Save Not Allowed", since opensa2 cannot save yet.

## Instant action setup (do_multiplayerSetup 0x5c2240, MultiplayerSetupDlgProc 0x5c2270)

The same dialog serves multiplayer; without a network the network-only
controls (lock, replay, chat, file transfer, show_all, kick, ready
lights, Armada column) are not made. Coordinates are on the 800×600
screen; label keys are in label.map section `multiplayer_setup` unless
noted.

- **Background.** `bitmaps\multisetup\instactionbkg.bmp` (0x71f5d0;
  multiplayer uses multiplaysetupbkg.bmp).
- **Title.** `title`, TextLabel (345, 6, 178×20), size 20, TITLE_COLOR,
  left aligned.
- **Column headers.** TextLabels at y 54, height 14: `comm` (16, w 40),
  `player_name` (60, w 140), `side` (213, w 75), `teams` (377, w 35).
- **Player rows.** Eight, at y = 88 + 20k:
  - Comm square: a 16×16 ShellButton at (30, y) in a RadioBox; it chooses
    the player the colour buttons set (UpdateSelectedPlayer).
  - Name: ComboBox (51, y), 146 wide, `opponentbutts\oppobutt*`
    (norm, _high, hilit; list: oppoback, hover oppoglow). Entries
    `empty`, `computer_easy`, `computer_medium`, `computer_hard`.
  - Side: ComboBox (203, y), 86 wide, `racebutt*`. Entries: the races by
    their ODF `instantActionSlot` (0 fed, 1 borg, 2 rom, 3 kling, 4 card,
    5 species8472), shown by `displayKey` (Dynamic_Localized_Strings),
    then `random`.
  - Teams: ComboBox (375, y), 62 wide, `teambutt*`. Entries `team_1` ..
    `team_8`, `observer`.
- **Colours.** `random` on LARGE_BUTTON_A (largecenter) at (49, 276);
  eight 16×16 buttons at (273 + 20i, 276) filled with TeamColor i + 1
  (teamcolor.odf: white, red, blue, green, yellow, purple, cyan, brown).
  A colour in use by another player shows black (screenshots).
- **Map.** Its title (`<STEM>_MAP_NAME` in Dynamic_Localized_Strings) at
  (496, 54), "<n> `players`" at (496, 70), the game type's objectives
  (`GT_TEAM_OBJECTIVES` for the team game) at (496, 102); a MiniMap at
  (623, 129) on `multiset\mapback.bmp` with `bzn\<map>.bmp`.
- **Map toggles.** ShellButtonSelBox / ShellToggleButtons with
  `mapbutts*` (114×22: a box, the rest transparent for the text, drawn
  at its own size): `select_map` (496, 135), minimap (496, 160), shroud
  (496, 185, a 163 wide control; `shroud_fog_on_on`, `_off_on`,
  `_on_off`, `_off_off`), placement (496, 210; the text names the current
  mode: random reads `fixed_placement_on`, "Random Placement", fixed
  `fixed_placement_off`, "Fixed Placement"; seen in the game). With fixed
  placement a start location display button appears below it (496, 235):
  `show_all`, `show_available`, `show_allies`
  (setStartLocationDisplay 0, 1, 2; seen in the game). A ShellToggleButton (ToggleButton 0x5a68c0)
  only swaps its text; the bitmap does not stay down.
  - Minimap: both states read `hide_minimap_off`. The map picture is
    hidden until the button is clicked, and the button then disappears
    (seen in the game). opensa2 keeps the button.
  - Placement: random gives each player a random start and shows no
    start spots (the dialog hides the start location display unless
    getStartLocationType is 1, 0x5c600a); fixed shows them on the MiniMap as grey squares, and the
    one clicked turns white and becomes the player's; clicking another
    moves the choice there (seen in the game). With random placement
    every player gets a random start spot (seen in the game). With fixed
    placement, GameSetup::EnsureEveryoneAssignedStartLocation (0x547140)
    gives each game player without a spot the lowest one still free. AddStartSpots (0x5c7ec0) puts a 10×10 button
    for each start location (Camera_N) at (623 + x, 129 + y) in a
    150×150 frame: the map's longer side fills it, the shorter is
    centred, x from min x, y = height − (z − min z) scaled. They are
    TeamColor 0 ("empty") until picked, then white.
- **Starting resources.** ShellMultipleToggleButton `optbutt*` at
  (399, 351): `sr_normal`, `sr_lots`, `sr_unlimited`.
- **Buttons.** LARGE_BUTTON_A at x 393: `defaultSettings` y 412, `save`
  438, `load` 464, `advanced` 526. `previous_menu` LARGE_LEFT (11, 575),
  `launch` LARGE_BUTTON_A (314, 576), escape_menu/`load_game`
  LARGE_RIGHT (616, 575).

### Map select (MapSelectDlgProc 0x5b81e0)

- A 407×288 window at (196, 156), `multisetup\mapselect\mapselectbkg.bmp`.
- Fourteen FileSelectButtons of 345×14 at (31, 30 + 16k), text size 12,
  TITLE_COLOR, in a RadioBox. Their text (UpdateText 0x5b7420) is the
  map's title, " (", the player count, " ", `players`, ") (", the file,
  ")".
- A medium scroll bar at x 385 (arrows 19×15 at y 31 and below the bar,
  `SharedButtons\scrollbars\med*`).
- multiplayer_map_select/`select_map_button` SMALL_LEFT (17, 260),
  `cancel_button` SMALL_RIGHT (272, 260).
- Filters (game type, max players) are ComboBoxes at (40, 6) and
  (242, 6); opensa2 does not show them yet.

### Advanced (MultiplayerAdvancedOptionsDlgProc 0x5ba900)

- A 500×450 window at (150, 75), `multisetup\advanced\ADVANCEbkg.bmp`.
- Toggles 163×24: left column `ADVtextbutt*` (box on the right, text
  right aligned) at x 42, right column `ADVtextbutt*R` (box on the left)
  at x 285; rows 26 apart from y 79. Left: (observers, lock: network
  only), warp, starting resources, officer limit (`ol_*`), tech level
  (`tech_level_zero` ..`five`), infinite resources, trek physics. Right:
  trade, give units, ferengi, random map, cease fire (`timed_peace_*`),
  special weapons auto, mothership movement.
- Sliders (STANDARD_SLIDER 183×14), title centred over 200 pixels, end
  labels from game_settings:

  | Slider | Title (x, y) | Slider (x, y) | Range | Value |
  |---|---|---|---|---|
  | game_settings/damage | (24, 36) | (34, 53) | 1..39 | × 0.05 |
  | game_settings/global_build_time | (267, 36) | (277, 53) | 1..59 | × 0.05 |
  | game_settings/game_speed | (24, 287) | (34, 303) | 1..6 | |
  | game_settings/depth | (24, 319) | (34, 335) | 0..2 | |
  | build_time (AI) | (277, 261) | (277, 278) | 0..AI_SLIDER_RANGE | |
  | resource_cost (AI) | (277, 294) | (277, 311) | 0..20 | |
  | game_settings/global_unit_cost | (267, 327) | (277, 344) | 1..40 | × 0.05 |

- `close` SMALL_LEFT (20, 420), `default` SMALL_RIGHT (376, 420).

### What the options do in the game

- **Map depth.** GameSetup::GetMapDepth: 0 shallow, 1 normal, 2 deep
  space. Terrain::SetProperMapHeightBounds (0x49be50) sets the map's
  height bounds from RTS_CFG's SKINNY_SHIP_COMBAT_*, SHIP_COMBAT_* or
  DEEP_SPACE_SHIP_COMBAT_* floor and ceiling (opensa2 does this). Deep
  space changes more:
  - The overhead camera zooms and pans by height steps
    (ParabolicCamera::Zoom 0x4dfbd0, Pan 0x4dfa50, mUpdateMatrix).
  - Planets are not impassable in the path planner. Their 1.1 x radius
    square costs cfg_WARP_INHIBITION_COST in both the normal and the warp
    planner (Planet::InitializeGeometry 0x4b4f0d), plus the usual no-warp
    circle.
  - Scrap marks nothing (Scrap::InitializeGeometry 0x4a584c).

  Ships pass above and below them. opensa2 does this too: in deep space a
  planet is a sphere at its height. Paths may cross it, and a ship is
  only pushed out where its height cuts the sphere (nav.Obstacle.sphere).
  How the original keeps ships at the planet's own height out of it was
  not traced. Our scrap never marked anything.
- **Trade and Give Units.** Instant trade lets allies give each other
  resources from the comm panel, and Give Units lets them give crafts;
  see [comm-panel.md](comm-panel.md).
- **Starting resources.** Race::GetStartingResource (0x48c290): index 0
  and 1 read the race ODF's `normal*` / `lots*` amounts (RTS_CFG.h's
  MP_STARTING_RESOURCE only names the keys); index 2 gives RTS_CFG's
  MAX_DILITHIUM, MAX_METAL, MAX_LATINUM, MAX_CREW, MAX_BIOMATTER, and
  Team+0x24e is set, so Team::Add* / Set* (0x496d40..0x4970a0, AddCrew
  0x4974b0) change nothing: the amounts stay.
- **Warp.** GameSetup::isAllowWarpSpeed, read by cCraftControl::TryWarp.
- **Shroud and fog.** GameSetup::isShroud / isFog, read by the Scanner
  (FullSweep, IsFogged, IsShrouded) and the radar: RadarComponent::Render
  (0x4e8f40) draws its fog sprite layer only with fog on and its shroud
  sprite layer only with shroud on.
- **Game speed.** getGameSpeedSlider, read in Program::GameDoOne.
- **Weapon Strength.** GetDamageModifier (+0x328), multiplied into all
  damage in Craft::DamageAlloc (0x4c5cab).
- **Ship Build Time.** GetBuildTimeModifier (+0x32c), in
  GameObjectClass::Get_Build_Time (0x4ce2a0) for classes with the SHIP
  (bit 1) or EVOLVE (bit 19) flag of +0x1d4, except 8472_mothership.odf.
  The flags are the class's ODF booleans, named by the table at 0x70477c.
- **Global Build Cost.** GetUnitCostModifier (+0x330) in Get_*_Cost:
  trunc(cost × modifier × AI handicap).
- **Officer Limit.** RTS_CFG's MP_OFFICER_LIMIT list (key, limit), shown
  in its order. Team::PreLoadAll (0x495bf4) takes GetMaxOfficers, capped
  at MAX_OFFICERS, into Team +0x164; Team::GetMaxOfficers (0x497560) is
  that × the race's `maxOfficerMultiplier` (Race +0x274).
- **Tech level.** Program::GameOpenPostLoad (0x48504a) loads
  techlvl.odf's `techfile<N>` (default tech1.tt) for all teams. At level
  4 (Free Tech) the AI's build lists skip research stations and pods
  (AIP::m_Ask_For_Some_Of_These_Units 0x4242d5) and every tech level
  counts as reached (m_UpdateTechnologyLevel 0x4248c7).
- **Cease fire.** getPeaceTime: the index into the floats at 0x6b6b20
  (0, 300, 600 s). CeaseFireMonitor (0x65f780) is over at once without
  one; Simulate (0x65f7f0) says topic 0x57 (CeaseFireOneMinuteWarning)
  at a minute left and 0x58 (CeaseFireOver) at the end. Until then
  Craft::FireAtRegular / FireAtSpecial fire nothing and
  CraftProcess::Attack drops the attack (SetCommand 3).
- **Ferengi.** isFerengiAllowed: AI::Process runs AIFerengi only with it;
  SalvageProcess / TraderProcess::Init remove their ship without it.
- **Infinite Moons/Planets.** isInfiniteResources: ResourceInterface::
  MineResource (0x4d65f0) treats every resource as infinite.
- **Special Weapons Auto.** isAutoSpecialWeapon: CraftProcess::Init
  (0x42f7e5) sets the special weapon autonomy (+0x1c) to 2 with it, 0
  without; SetSpecialWeaponAutonomy (0x437a30) only works with it.
- **Mothership Movement.** isAllowMothersMove: without it
  CraftProcess::Handle_New_Command (0x4306dc) ignores every command to
  the 8472 mothership and Craft::GetAction (0x4c6fb7) offers none.
- **Physics.** isTrekPhysics: CraftClass::mLoadPhysics (0x4c0640) reads
  `trekPhysicsFile` (then `physicsFile`) with it, `physicsFile` without.
- **Starting units.** getStartUnitType has no control in the instant
  action setup.

opensa2 keeps the setup between games and in `gamesetup.cfg` (Save /
Load Settings). The Random button does nothing in the game (seen in
the game); opensa2 draws it and leaves it at that. Not yet checked
against the game: how the map select list marks its selection.

## Instant action end (GameTypeToTheDeath)

GameTypeFactory::Create (0x47c910) gives instant action
GameTypeToTheDeath. GameTypeGeneral::Simulate (0x47cf70) keeps a state per
start location (+0xc, 9 entries): 1 active, 2 eliminated, 3 vanquished,
4 victorious.

- **Alive.** CheckAll (0x47dad0): a team with a start location is alive
  while it has a Craft that is not derelict (Craft +0x1bf) and not a
  planet (vt+0xc).
- **Victory.** When every two alive teams are confirmed allies with allied
  victory, the alive active teams become 4. Simulate then makes the other
  active teams 3 and calls GameOver; with no team active, GameOver too.
- **Eliminated.** 0x47dbf0: the local player without crafts reads
  EVENTS_ELIMINATED (ComputerVoice topic 0x42, LocalEliminated); the
  message goes when they have a craft again. The game goes on.
- **GameOver (0x47d630).** Sets +0x34 and the time, SetWinner for each
  victorious team, ForceFogAndShroud(false). State 4: MessageYouAreVictorious
  (topic 0x40, LocalVictorious), the chat lists the other victors under
  GT_Also_Victorious, overlay EVENTS_VICTORY. State 3: topic 0x41
  (LocalVanquished), the victors under GT_Victorious, EVENTS_FAILURE.
- **Victor lines (0x47d6f0).** Header, then GT_Victorious_Player_Begin +
  name + GT_Victorious_Player_End for each other game player (slot types
  1, 3–6) in state 4; nothing when there is none.
- **Overlay (0x47d1e0).** OverlayText::AddMessage at (600, 250), justify 0,
  white, title font.
- **Closing.** 60 s after GameOver the game ends (Transport vt+0x70).

## Starting units' placement (SetupDefaultUnits 0x488ab0)

Each team's start point is its Camera_<n> path's first point
(Team::GetStartLocation 0x497740). The race's start units go there in
order, unrotated (Matrix34SetPositionAndRotation with no rotation), each
on a spiral: with k starting at 1 and growing by 1/12 per try, the point
250 k out at the angle 2 pi k (x + sin, z + cos), the first the class
may be placed at (CanPlaceHere, class vtable +0x8); past k = 40 the
start point itself. k carries on from unit to unit, so the starbase
lands 250 out "north" of the start point and the ships spiral round it.
