# The Technology Tree window

The window behind Technology Tree in the in-game Options menu. Addresses
are in the GOG / CD Armada2.exe (the same build).

## The window (do_TechTreeWindow 0x5de0a0, TechTreeWindowDlgProc)

- **Background.** multiconnect\TechTree.bmp (TECHTREE_WINDOW_BACKGROUND),
  800 × 600.
- **Title.** label.map techtree_window "title", at (0, 45), 798 wide and
  20 high, centred, in TITLE_COLOR (white).
- **The text box.** Dialog control 0x841 (g_techTreeWindow, a Chat),
  moved to (85, 80), 600 × 420.
  - The font is Courier, 12 high, weight 500.
  - The text is sStaticTextColor 0x6c6c6c on a black brush
    (WM_CTLCOLORSTATIC).
  - It shows 75 columns (0x724d90) and 33 lines (0x724d8c) at a time.
- **Scroll bars.**
  - Vertical, at x 702: medscrtabtop at y 82, medscrtabbott at y 482,
    the bar between them, medscrollslider as the tab.
  - Horizontal, at y 520: medscrolltableft at x 85, medscrolltabright at
    x 660, medscrollbarlr behind, medscrollsliderlr as the tab.
  - The lines come from EM_GETLINECOUNT and the columns from the longest
    EM_LINELENGTH. A step scrolls the edit box with EM_LINESCROLL.
- **OK.** "OK_button" on LARGE_BUTTON_A (sharedbuttons\largecenter*.bmp,
  172 × 22), centred, its bottom at 590. It sets g_shellMode 0xb and
  closes.
- **Free Tech.** With GameSetup::getTechLevel 4, the box shows
  TECHTREE_UNAVAILABLE instead of the tree.

## The text (TechnologyTree::ToText 0x49a110)

The tree is the player's team's TechnologyTree (g_technologyTreeArray).
Only the player's race is shown (Team+0x244 → race +0x448).

### TechItems

- One per name in the tree file, sorted by name (stricmp). Lookups use a
  binary search.
- Fields:
  - +0 the ODF name;
  - +4 available;
  - +8 how many exist;
  - +0xc possible;
  - +0x10 prerequisites, a list in file order;
  - +0x14 dependents, in the order they were added;
  - +0x18 its TechInfo.
- **mAddWithDependencies** (0x499000):
  - A line marks its item possible and replaces its prerequisites.
  - It adds itself to each prerequisite's dependents.
  - Available is possible and every prerequisite existing.
- **-1 and -2.** A -1 line makes the item impossible, and with it
  everything depending on it (mMakeMeAndAllDependentOnMeImpossible
  0x4992e0). -2 makes only the item itself impossible.
- **Updates.** Created and Destroyed keep the counts and the dependents'
  availability up to date.

### TechInfos (mComputeTechInfo 0x499c50)

One per item, 0x50 bytes:

| offset | field |
|--------|-------|
| +0 | the name, at most 31 characters |
| +0x20 | the kind |
| +0x24 | the race |
| +0x28 | the level, −1 until computed |
| +0x2c | the parent |
| +0x30 | secondary parents |
| +0x3c | children |
| +0x48 | isShipUpgrade |
| +0x49 | "printing my last child" |
| +0x4a | no physicsFile |
| +0x4c | the item |

1. **Kind and name.**
   - A game object (kind 0) takes `unitName`, `isShipUpgrade` and its
     class's race. Its `physicsFile` is checked too.
   - A weapon (kind 1) takes `wpnName`.
   - Anything else is kind 2, with a log warning.
2. **Races.** Each game object with a race passes it on to its
   prerequisites and dependents (mSetRaces), recursively. It only fills
   races that are not set yet. Each weapon then takes its first
   prerequisite's race.
3. **Levels.** Each info of the player's race whose level is still −1
   and whose item is possible:
   - Level and parent: it starts at level −1. Each possible prerequisite
     with a higher level (FindMaxLevel, recursive) becomes the parent.
     The first of equal levels wins. Then the level goes up by one.
   - It is added to the parent's children.
   - **Secondary parents.** The other possible prerequisites become
     secondary parents, unless the parent depends on them
     (mDependentOn).
     - mDependentOn follows the parent and the secondary parents up the
       tree.
     - FindMaxLevel instead checks the parent's parent and the parent's
       own secondary parents.
     - The list is sorted by TechInfo address, which is item order.
4. **Groups** (CreateSecondaries). For each info of the player's race
   with a level:
   - Its first child with secondary parents leaves the list (the last
     child takes its slot).
   - The child goes into a new group node (kind 3), together with every
     other child that has the same secondary parents.
   - The group joins the children. This repeats until no child has
     secondary parents.
   - Children are sorted with sSortChildren: no-physicsFile items
     first, then by kind, then by name. A group sorts by its first
     child's first secondary parent.

### Printing

- **Roots.** Each info of level 0 and the player's race, in item order:
  "\r\n", "*" if not available, the name, "---" if it has children.
  Then its children.
- **Children.** For each child, set "printing my last child" (+0x49).
  - A child after the first starts a new line: the ancestors' columns
    (mPrintNextLine), then the node's own name as spaces.
  - Every child but the first, and every child of a group, gets
    " |-", or " \-" for the last.
  - Then the child (PrintGraph).
- **mPrintNextLine(x).** First x's parent's columns. Then x's name as
  spaces (the name length, plus one for "*"), unless x is a group. Then
  "   " if x is printing its last child, else " | ".
- **PrintGraph.**
  - A group prints each secondary parent of its first child as "(name)",
    "*" first if unavailable, with a new line and the parent's columns
    after each.
  - Then the group's children.

## opensa2

- **The text.** armada.sim.techtext: `build` makes the items from the
  TechTree and the ODFs, and `toText` reproduces the steps above.
  mapview.techTreeText runs it for the player's team, race and
  buildings.
- **The window.** src/frontend/techtree.zig draws it in sokol's
  fixed-width debug font, 8 pixels a column, in the original's grey on
  black. The arrows, the mouse wheel and the cursor keys scroll. OK,
  Enter or Escape go back to the in-game menu.

## Possible vs available (build buttons)

- `TechnologyTree::Possible` (0x498cd0): false for -1 and -2 items and
  for anything that depends on a -1 item
  (`mMakeMeAndAllDependentOnMeImpossible` 0x4992e0); a -2 item does not
  block its dependants.
- `Producer::UpdateBuildButtons` (0x4b8c40): an impossible item's button
  slot is set to an empty mode (nothing shown, not clickable); a possible
  one is shown, enabled only if `Available` (requirements met). The
  keyboard shortcuts check `Possible` too
  (`PopupPaletteImp::mProcessKeyboardInput`).
- Missions load `techtree/<mission map>.tt` (e.g. a2_fed01.tt), which
  includes the base tree and marks what the mission rules out with -1.

opensa2: `World.techPossible`; `techAllows` also requires it. The palette
leaves impossible items out and the remaining buttons close up (the
user's report of the original; the empty-mode slot above does not show
as a gap there). Number keys pick the n-th shown button; orders for
impossible items fail with NotBuildable.

## What an item still needs (build button verbose tooltip)

ModeInfo::ButtonVerbose (0x4e72b0) ends a build or special-weapon
button's verbose tooltip with `TechnologyTree::ShowDependencies`
(0x49a500) for the player's team. Through mShowDependencies (0x49a5e0)
it writes this.

Per-team TechInfo fields:
- +0x4: available (requirements met);
- +0x8: how many exist;
- +0xc: possible;
- +0x10: its requirements;
- +0x18: the TechItem. The TechItem name is the ODF's `unitName` (a
  weapon's `wpnName`), localised. TechItem +0x48 is `isShipUpgrade`.

What it writes:
- **Header.** For the item: nothing if it is available or a ship
  upgrade. Otherwise a new line with "<name> " and GUI_CP_REQUIRE.
- **Possible.** If the item is not possible, nothing more.
- **Requirements.** Each requirement the team has none of goes on its own
  line (one that is possible and exists is skipped). A requirement is
  listed once (a visited list) and expanded the same way, unless it is
  itself available, which ends its branch.

So the list is the direct missing requirements, followed by what those
still lack, down to something that can be built now.

opensa2: `World.techNeeds` and mapview's `paletteTooltip`
(`techItemName`).
