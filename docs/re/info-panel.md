# Single-object info panel (ShipDisplay)

ShipDisplay (0x4efe20-0x4f3fd0) is the bottom info panel. PostLoad
(0x4eff80) builds one widget per layout area; DetermineSelectedDisplayType
(0x4f2ee0) picks none / single / single builder / multi small / multi
full, and DisplaySingleObject (0x4f3770) draws a single object.

## Widgets (ShipDisplay fields, layout keys)

| field | widget | layout area |
| --- | --- | --- |
| +0x90 | ClassText | infoSingleClassTextArea |
| +0x94 | NameText | infoSingleNameTextArea |
| +0xbc | PopulationText | infoSingleCaptainTextArea |
| +0xb8 | CargoAmtText | infoSingleCaptainTextArea |
| +0xc0 | PlanetOwnerText | infoSinglePlanetTeamTextArea (not drawn here) |
| +0x9c | RaceIcon | infoSingleRaceIconArea |
| +0xa0 | HealthBar | infoSingleShieldBarArea |
| +0xb0 | ConstructionBar | infoSingleConstructionArea |
| +0xa4 | CargoBar | infoSingleDilithiumBarArea (sprite infoSingleDilithiumBar) |
| +0xa8 | PlanetaryMetalBar | infoSinglePlanetMetalBarArea (same sprite, PlanetMetalBar colours) |
| +0xac | WireframeIcon | infoSingleWireframeIconArea |
| +0x88/+0x8c/+0x98 | crew / energy / officers | infoCrewNum, infoEnergy, infoOfficers |

## What DisplaySingleObject draws

Always the class text and, at the end, the wireframe icon. Then by the
object's flags (GameObject +0x14):

- Craft (0x8):
  - race icon, name, crew if the object has crew;
  - planets (vtable +0xc): PopulationText, PlanetaryMetalBar; colonised
    ones also two systems, officers and a construction bar; then return;
  - other craft: officers, hull bar; freighters and cargo carriers
    (0x80, 0x80000000) CargoAmtText and CargoBar; constructors (0x20)
    and colonies the construction bar; energy; the five systems.
- Not a craft:
  - with a ResourceInterface (+0x17c): the CargoBar (moons, latinum);
  - else with 0x40000 (a ConstructionObject: a station being built):
    the construction bar;
  - the name only with 0x4000.

PopulationText (0x4f6600): colonizable planets (class +0x494) show
PLANET_POPULATION, a space, the level text (Planet::GetPopulationKey
0x4b5b20: s_populationKeys by the planet's level, PLANET_UNPOPULATED ..
PLANET_HEAVY) and the population in brackets; the rest
PLANET_UNINHABITABLE. Texts from Dynamic_Localized_Strings.h.

Bars (StandardBar::Render): the whole sprite in the disable colour, the
filled part in the bar colour. CargoBar: total left / total of the
object's resources, in ResourceComponent::s_ResourceColor of its first
resource (set up at 0x50a1a0: dilithium white, latinum yellow, metal
0.8 grey, biomatter red). PlanetaryMetalBar (0x4f5520): metal left /
the class amount (biomatter for a Species 8472 player).

WireframeIcon::GetWireframe (0x4f7a60) looks for a single picture
"<name>_s" first (planets and moons have one in gui_global.spr), then
the wireframe frames "<name>w<n>".

The layout file defines infoSingleDilithiumBarArea twice; the game uses
the first (the bar sits beside the class text). Across files the
including file wins: gui_interface.cfg includes gui_glob16x12.cfg and
both define the minimap filter areas, and the game draws
gui_interface.cfg's (small buttons). So layout lookups
(odf.Object.getFirstList) take the definition from the outermost file,
and the first one within that file.

Tooltips (GetTooltip, built from Dynamic_Localized_Strings.h keys):

- PlanetaryMetalBar (0x4f55a0): GUI_SD_BAR_PLANET, a space, the metal
  left (eResource 4; biomatter, 5, for a Species 8472 player), a space,
  GUI_SD_BAR_METAL_LEFT / GUI_SD_BAR_BIOMATTER_LEFT.
- CargoBar (0x4f4940), for resources: a moon whose ResourceInterface
  +0x18 is set (endless) GUI_SD_BAR_DLTH_INF; other moons
  GUI_SD_BAR_DLTH_MOON, the dilithium left (eResource 2),
  GUI_SD_BAR_DLTH_LEFT; latinum nebulae GUI_SD_BAR_LATINUM, the latinum
  left (3), GUI_SD_BAR_LAT_LEFT. Freighters: GUI_SD_BAR_FREIGHT_IS /
  GUI_SD_BAR_CARGO_IS with GUI_SD_BAR_PERFULL (not done).
- The verbose variants (GetVerboseTooltip) use the ...X_LEFT keys and
  GUI_CP_SENTENCE_END (not done).

StandardBar::Render (0x50afd0) draws the bar sprite over the whole
layout rectangle (width and height + 1), the filled part with
DrawPartial2D. In the original screenshots the moon bar is about 1.8
times the planet bar's width, as the two areas' widths (340, 190) say.

## opensa2

mapview `drawInfoSpecial`: planets, resource moons and fields, and
stations under construction; `drawInfoCargo`: freighters and cargo
ships. Our population level is the highest
level whose RTS_CFG population the planet has reached (the original
keeps a level field at Planet +0x2b0).

Colonised planets (Planet +0xec set; ours: `colonized_by` >= 0) add the
first two system rows for the planet (infosystem0 and 1 through
g_IconToEnum at 0x70b668: sensors and shield generator, the systems a
planet's ODF gives hit points), the officers row and the construction
bar, all drawn without the craft path's checks. Ours shows the type's
officer cost; the construction bar shows the planet's build queue.

A screenshot of the original (a colonised class L planet) confirms the
layout: the wireframe icon; sensors and shield generator rows (a planet
without its shield shows a grey 0); crew and officers; the metal bar at
infoSinglePlanetMetalBarArea, drawn with the sprite of layout key
infoSingleDilithiumBar (ShipDisplay ctor 0x4f0dea: LoadSprite with that
key and "large_metal_bar" only as the default; the texture area the
sprite file gives large_metal_bar is empty) in
infoSinglePlanetMetalBarColor / DisableColor;
the empty construction bar at infoSingleConstructionArea; name, class and
population text; and the colonists' race emblem at the right. Like any
craft, a planet shows its crew and race emblem (the part of
DisplaySingleObject before the planet branch).

Two more screenshots (the planet shield being built, and done) show the
shield generator row as a grey 0 until the shield stands, then 100 in
green; while it is built, the construction bar fills in its colour. A
planet has `shieldGeneratorHitPoints`, so opensa2 greys that row while
`Entity.planet_shield` is unset.

ConstructionBar::GetBarValue (0x4f4f50): a Producer that is building
shows elapsed / GetBuildObjectTime; a Colony shows its colonists sent
(Colony +0x258 - +0x254, of +0x258); anything else 0 of 1.

## Planet shields

A planet is a Producer: its ODF lists `buildItem0`, a PlanetShieldClass
object (classLabel `planet_shield`; ctor 0x4cea30 reads `hitPoints` to
+0x1e0 and `hitPercent` to +0x1e4). Planet::UpdateBuildButtons
(0x4b55a0) disables a planet-shield button once the planet has one
(Planet +0x2cc). Planet::FinishBuild (0x4b5b70) makes no object: it sets
+0x2cc, puts the shield's hitPoints into the planet's shield block
(+0x1e0: enabled byte, maximum, current; hitPercent into +0x8), has the
computer voice say topic 0x30 and pops the queue. Planet::DamageHull
(0x4b56c0) never harms the hull: a tenth of the damage is taken off the
population instead.

opensa2: `Kind.planet_shield`, `ObjectType.planet_shield_points`,
`Entity.planet_shield` (save version 10). Planets start without shields
and do not recharge until the shield is built. Only a colonised planet
builds, for its colonists' team (`World.builderTeam`), one shield at a
time (`World.shieldBuildable`). Not yet: the voice line, hitPercent, and
the damage to population (planets are not attacked yet: combat).

Trade goods are named by the key the loading station lists
(GetNonResourceNameKey 0x4aea00 returns the cGoods name key, read from
the station's `cargoKey1`..`12`). opensa2 records the station and an
index into its list when a cargo ship loads; which entry the original
picks in LoadCargo (0x4ae1c0) is not worked out, so ours is a stand-in.

CargoAmtText (0x4f6ae0, GetCargoKey 0x4f6a00): freighters (flag 0x80)
and cargo ships (0x80000000) show "%s: %d" with GUI_SD_CARGO_<kind>
(eResource 0 crew, 2 dilithium, 3 latinum, 4 metal, 5 biomatter) and the
amount rounded down, or GUI_SD_CARGO_EMPTY, in the resource's colour.
CargoBar for them: amount / GetMaxResourceSpace; tooltip
GUI_SD_BAR_FREIGHT_IS / GUI_SD_BAR_CARGO_IS, the percentage
(x 100 + 0.5, truncated) and GUI_SD_BAR_PERFULL.
