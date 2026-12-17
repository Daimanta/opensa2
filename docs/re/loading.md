# Loading screen

Program::GameOpen (0x485880) wraps the map load in LoadBarStart /
LoadBarEnd; each step calls LoadBarNext (0x601910, typed steps,
eLoadBarType) and RenderLoopAssetLoadStatusUpdate (0x598ba0), which
draws a frame:

- the "LoadAssets" scene set up by RenderLoop_Show_Splash_Screen
  (0x598ff0): a white directional light, the background instance with
  `mbg02.sod` turned by pi, and the foreground instance `logo.sod`
  (nodes LOADING1..6) placed 700 in front of the camera;
- a list of the last 18 status messages is kept while
  Armada_AssetLoadStatusVisible (0x773be4; set by the splash screen,
  cleared by RenderLoop_Kill_Splash_Screen), and the default font is
  set to blue; no text shows on the mission loading screen in play
  (playtest), so we draw none;
- the progress bar: LoadBarComputeFraction (0x601ce0) of the width less
  40, from x 20, 25 above the bottom, 10 high, colour (0, 0.8, 0.99)
  with 0.8 alpha.

There is no separate mission briefing screen: the briefing text is the
objectives display's GUI_OD_BRIEFING_SUMMARY part (ObjectivesDisplay::
PostLoad 0x50ca50), shown in game.

opensa2: mapview `beginLoad` / `loadingFrame`: the map's object models
are built a few per frame behind the loading screen (bar = models built
of those to build, then the map), then the map loads as before. No
status text, as in normal play.
