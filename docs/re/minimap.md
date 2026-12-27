# Minimap (RadarComponent, MapRadar.cpp)

## Layers

RadarComponent keeps four dynamic 128x128 canvases, created by
InitializeDynamicSprite (0x4e92b0) from 0x4e9520 with these materials:

| Canvas                    | Global   | Material   |
|---------------------------|----------|------------|
| fog                       | 0x763874 | fog (30%)  |
| shroud                    | 0x763878 | alpha      |
| warpSuppression           | 0x763880 | additive   |
| map                       | 0x76387c | additive   |

The render function (0x4e8e70) draws, in order: the background sprite, the
warp-suppression canvas, the map canvas, RenderMapObjects (0x4ea4c0) twice,
fog (when GameSetup::isFog), shroud (when isShroud), message marks, the
camera frustum and the off-map markers.

## Area

The constructor (0x4e885c) spans the square minimap over the longer side of
the terrain's bounds (g_terrain 0x739590, the BZN header's), with the shorter
side centred and no margin. RenderOffMap (0x4eac10) paints the strips beside
the shorter side black. ParabolicCamera::Pan (0x4dfa50) clamps the look-at
point to the same bounds, per axis.

## Cached map (CacheMap 0x4e9e40)

Clears the map canvas and calls UpdateMapObject (0x4e9b40) for every
object, then clears the warp-suppression canvas and paints each no-warp
zone into it.

### Map sprites

Only classes with a map sprite are painted: GameObjectClass reads the ODF
keys `mapSprite` (default "none") into class+0x18c and `mapSize` into
class+0x188 (flag at +0x184). In the stock data only nebula and asteroid
field ODFs set them (sprites `map_nebula1`..`map_nebula5` and `map_abelt`
in gui_map.spr, each a full 128x128 texture).

ComputeDot (0x4e99d0) maps the position to a texel (x, and 1 - z for the
row; times 128 with truncation, clamped to 127) and a square of side
`mapSize` (from the class's virtual +0x24 when set; craft without it get
2 or 3; others 1), centred with side/2 subtracted, clamped to the map.

The blend (BlendPixels_* chosen by SelectPixelBlendFunction 0x4e98d0, e.g.
XRGB8888 at 0x4e7c80) walks the square and, per texel, takes
f = 1.5 - (2dx²/w² + 2dy²/h²) from the centre texel; f < 0 is skipped,
f < 1 scales the source. The source is the sprite texture's texel at the
same map coordinates (so the texture is a colour field over the whole map),
and it is ORed into the canvas.

### No-warp zones

For each object whose class's virtual +0x20 (GetWarpSuppressionRadius)
returns true, a disc of that radius (in map units: radius / RadarComponent
+0x5c) is filled with ST3D_Colour_Purple (0.314, 0, 0.188; set at
0x620050).

- PlanetClass (0x4a9920): class radius (+0x1c8, the model bound) times
  RTS_CFG `cfgPLANET_DEWARP_RADIUS_MULTIPLIER`.
- BlackHoleClass (0x49d470): class radius times
  `cfgBLACKHOLE_DEWARP_RADIUS_MULTIPLIER`.
- Other classes: none.

## opensa2

src/tools/mapview `Minimap.cacheMap` rebuilds one additive layer every scan
(0.5 s): purple discs, then map sprites ORed on with the same weighting.
Both multipliers are read from RTS_CFG.h at run time. The stock black hole
model has no size data in our loader, so black holes fall back to their
`GravityRadius`.
