# Save and load

The original's Load Game and Save Game screens, and how opensa2 saves.

## Screens

Both are dialogs drawn over `bitmaps\Backgrounds\LoadSaveBG.bmp`.

- **Load Game.** do_loadGame (0x5d4700) opens LoadGameDlgProc
  (0x5d48c0). In the editor (profile +0x84) it uses a Windows file
  dialog instead.
- **Save Game.** do_saveGame (0x5d92d0) opens SaveGameDlgProc
  (0x5d9320). In the editor it uses PromptSaveMission.

### Layout (800×600)

- **Title.** The section's "title" label (load_game or save_game), a
  TextLabel at (345, 12, 178×20) in white.
- **Buttons.** Each has a label from the screen's section.
  - Previous: leftButton at (30, 568, 150×22), previous_menu.
  - Load or Save: middleButton at (314, 568, 172×22), load_game_text or
    save_game_text.
  - Delete: rightButton at (620, 568, 150×22), delete_game.
- **The list.** middleLong buttons 641×30 at x 79, in a RadioBox (one
  selected at a time).
  - Load: 12 rows from y 61, 40 apart.
  - Save: 10 rows from y 61, 45 apart.
  - A row shows its save's description. Rows with no save are disabled.
- **Scroll bar.**
  - scrollTop at (769, 49, 24×16) and scrollBot at (769, 536, 24×16).
  - The track (ScrollBar) is at (769, 65, 24×473), with the scrollTab
    bitmap.
- **Save only: the name field.**
  - `EditField.bmp` at (154, 497).
  - An edit control at (161, 504, 476×28), limited to 40 characters
    (EM_LIMITTEXT 0x28).
  - It starts with the current mission's localized name.

### Behaviour

- **Load.** Loads the selected save (Program::QueueLoadASavedGame). In a
  game it first asks the abort_mission_popup Yes/No question.
- **Save.**
  - With a row selected, it asks the save_over Yes/No question and writes
    over that file.
  - Otherwise it writes the next free file name
    (SaveFileInfo::GetNextFreeSaveFilename).
  - The description is the name field's text (SaveGame 0x6039b0).
  - Then it shows save_game_success or save_game_failure in a one-button
    box (do_oneButton, OneButtonDlgProc 0x5d7730):
    - a 359×132 window at (220, 234) over `multiconnect\CRCCHECKING.bmp`;
    - the title across its top at (0, 4, 359 wide);
    - the message centred and word-wrapped in (10, 32, 329×68);
    - OK as `launchSMALL` at (107, 106, 145×22).
- **Delete.** Asks the delete_game Yes/No question, then deletes the
  file.
- **Saving is enabled** (SaveGameEnabled 0x5d92a0) unless any of these
  hold:
  - a cineractive is running (View_Record 2);
  - the difficulty is hardcore;
  - the mission script has disabled saving (g_scriptDisableSave).
  - The Escape menu shows its Save Game button greyed (no_save_game)
    when saving is disabled.

### Files (SaveFileInfo)

- **Where.** The save folder is made if missing (EnsureSaveDirectory).
  The list is every `*.sav` in it, in directory order
  (CreateFilenameList: _findfirst/_findnext).
- **Names.** New files are `s<n>.sav`, the first free n.
- **Header** (HeaderLoadResult). A type tag picks how the row is
  described:
  - `RPLY` replay, `INST` Instant Action, `MLTY` multiplayer:
    game_type_* labels with the date.
  - `NONE`: "No Known Description".
  - Anything else (single player): the saved description, a space, then
    the localized date and time of the save (LocalizeDateTime).
  - An unreadable file shows game_type_unloadable.

## opensa2

- **Folder.** Saves go to the opensa2 folder's `save` subfolder, as
  `s<n>.sav`. The format is opensa2's own; the original's saves are not
  read.
- **The file.** It starts with a header (armada.savefile): "OSA2SAVE", a
  version, and then:
  - the type (single player);
  - the time;
  - the description typed on the Save screen;
  - the mission (its mshell.set name);
  - the campaign and mission index.
- **The body.**
  - The running mission (armada.script.snapshot): the world, the script
    machine, the rule engine, and the host and game script state.
  - Then the view (mapview `ViewSave`): the camera, the selection and
    control groups, the explored minimap and remembered objects, and the
    cutscene and objectives bookkeeping.
- **Loading.** The mission starts as from the campaign menu (same map,
  same DLLs, ScriptInit). mapview then fills it from the body
  (`load_state`) before the first frame.
- **Screens.** src/frontend/saveload.zig follows the layout above.
  - The Load screen opens from the single player menu's Load button and
    the in-game menu's Load Game.
  - The Escape menu's Save Game works when mapview.canSave allows it:
    not in a cineractive, not on hardcore, and not after the script's
    DisableSave.
  - Rows show the description and the save time as YYYY-MM-DD HH:MM in
    UTC; opensa2 has no locale format.
  - The yes/no and message boxes use the Dlg2ButtBG box, as the Escape
    menu's do.
