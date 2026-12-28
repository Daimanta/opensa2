//! The info panel for the selection and the object under the mouse.

const std = @import("std");
const armada = @import("armada");
const render = @import("render");
const math = armada.math;
const sim = armada.sim;
const state = &@import("state.zig").state;
const HudButton = @import("state.zig").HudButton;
const MapState = @import("state.zig").MapState;
const addButton = @import("hud.zig").addButton;
const bar = @import("hud.zig").bar;
const constructionBar = @import("hud.zig").constructionBar;
const drawTooltip = @import("tooltips.zig").drawTooltip;
const hoverTime = @import("tooltips.zig").hoverTime;
const hullColor = @import("hud.zig").hullColor;
const m_world_get = @import("models.zig").m_world_get;
const offset = @import("hud.zig").offset;
const spriteKey = @import("hud.zig").spriteKey;
const stationProgress = @import("hud.zig").stationProgress;
const teamRace = @import("draw.zig").teamRace;
const tooltipDelay = @import("tooltips.zig").tooltipDelay;
const tooltipObject = @import("tooltips.zig").tooltipObject;
const uiString = @import("tooltips.zig").uiString;
const wireframe = @import("draw.zig").wireframe;

/// The info bar (SDInfoBar, PostLoad 0x4ef680, Render 0x4efc20): for the
/// craft under the mouse (ShipDisplay::AlwaysSimulate 0x4f2b25 keeps it,
/// any team), a strip at the top of the info panel, at the panel's
/// infoBarOffset_<n>: hull and shields in percent, crew and special
/// energy, each after its icon (`hull`/`shields`/`crew_amt`/`energy_amt`
/// rectangles and sprites, icon_<x> rectangles), then its class
/// (`unitName`) in shipNameColor at `shipName`, not the craft's own name.
pub fn drawInfoBar(m: *const MapState, hd: *render.hud.Hud, u: *const render.ui.Ui, area: []const u8) void {
    const index = tooltipObject(m) orelse return;
    const e = &m.world.entities.items[index];
    const t = e.object_type orelse return;
    switch (t.kind) {
        .ship, .starbase, .shipyard, .mining, .station => {},
        else => return,
    }
    if (!e.alive or e.construction < 1) return;
    const panel = hd.rect(area) orelse return;
    var ob: [24]u8 = undefined;
    const okey = std.fmt.bufPrint(&ob, "infoBarOffset_{c}", .{area[area.len - 1]}) catch return;
    const off = hd.rect(okey) orelse render.ui.Rect{ .x = 0, .y = 0, .w = 0, .h = 0 };
    const base: render.ui.Rect = .{ .x = panel.x + off.x, .y = panel.y + off.y, .w = 0, .h = 0 };
    const pct = struct {
        pub fn f(v: f32, max: f32) f32 {
            return if (max > 0) std.math.clamp(v / max, 0, 1) * 100 else 0;
        }
    }.f;
    // Shown value and percent healthy (UpdatePercentHealthy of HullText,
    // ShieldText, CrewNumText, EnergyText).
    const items = [_]struct { []const u8, []const u8, ?f32, f32 }{
        .{ "hull", "icon_hull", pct(e.health, t.max_health), pct(e.health, t.max_health) },
        .{ "shields", "icon_shields", if (t.max_health > 0) pct(e.shields, m.world.maxShields(e)) else null, pct(e.shields, m.world.maxShields(e)) },
        .{ "crew_amt", "icon_crew_amt", if (hasCrew(t)) e.crew else null, pct(e.crew, sim.World.maxCrew(e)) },
        // EnergyText (GetInformation 0x4edab0): the special energy as a
        // whole percent of the most (UpdatePercentHealthy 0x4eda70).
        .{ "energy_amt", "icon_energy_amt", if (t.max_special_energy > 0) @floor(pct(e.special_energy, t.max_special_energy)) else null, pct(e.special_energy, t.max_special_energy) },
    };
    // TextAndSprite::GetCurrentColor (0x4ec5d0): icon and number in one
    // colour, green above the race's crewYellowStatus (percent), yellow
    // above its crewRedStatus, else red.
    const rc = m.world.race_crew[@intCast(std.math.clamp(e.team, 0, sim.economy.max_teams - 1))];
    for (items) |it| {
        const v = it[2] orelse continue;
        const healthy = it[3];
        const c: [4]f32 = if (rc.yellow * 100 < healthy) .{ 0, 1, 0, 1 } else if (rc.red * 100 < healthy) .{ 1, 1, 0, 1 } else .{ 1, 0, 0, 1 };
        if (hd.rect(it[1])) |r| _ = hd.drawSprite(u, it[0], offset(base, r), c);
        if (hd.rect(it[0])) |r| {
            var vb: [16]u8 = undefined;
            hd.text(u, 22, base.x + r.x, base.y + r.y - 1, c, std.fmt.bufPrint(&vb, "{d:.0}", .{v}) catch continue);
        }
    }
    if (hd.rect("shipName")) |r| {
        const c = hd.colour("shipNameColor", .{ 1, 0, 1 });
        const shown = if (t.unit_name.len > 0) uiString(t.unit_name, t.unit_name) else e.odf;
        hd.textRight(u, 22, base.x + r.x + r.w, base.y + r.y - 1, .{ c[0], c[1], c[2], 1 }, shown);
    }
}

/// One unit, as the game's info panel shows it (positions from the
/// layout's infoSingle*/infoSystem*/info* areas): wireframe and hull bar,
/// subsystems in %, crew, officers, special energy, class.
/// Layout keys of the single-object display; a shipyard uses its own set
/// (infoBuild*), which leaves room for the build queue.
pub const InfoKeys = struct {
    wire: []const u8,
    shield: []const u8,
    sys_icon: []const u8,
    sys: []const u8,
    crew_icon: []const u8,
    officers_icon: []const u8,
    energy_icon: []const u8,
    crew: []const u8,
    officers: []const u8,
    energy: []const u8,
    name: []const u8,
    class: []const u8,
    race: ?[]const u8,
};

pub const info_single_keys: InfoKeys = .{
    .wire = "infoSingleWireframeIconArea",
    .shield = "infoSingleShieldBarArea",
    .sys_icon = "infoSystemIcon_",
    .sys = "infoSystem_",
    .crew_icon = "infoCrewNumIcon",
    .officers_icon = "infoOfficersIcon",
    .energy_icon = "infoEnergyIcon",
    .crew = "infoCrewNum",
    .officers = "infoOfficers",
    .energy = "infoEnergy",
    .name = "infoSingleNameTextArea",
    .class = "infoSingleClassTextArea",
    .race = "infoSingleRaceIconDisplayArea",
};

pub const info_build_keys: InfoKeys = .{
    .wire = "infoBuildWireframe",
    .shield = "infoBuildShieldBar",
    .sys_icon = "infoBuildSystemIcon_",
    .sys = "infoBuildSystem_",
    .crew_icon = "infoBuildCrewIcon",
    .officers_icon = "infoBuildOfficersIcon",
    .energy_icon = "infoBuildEnergyIcon",
    .crew = "infoBuildCrew",
    .officers = "infoBuildOfficers",
    .energy = "infoBuildEnergy",
    .name = "infoBuildName",
    .class = "infoBuildClass",
    .race = "infoSingleRaceIconDisplayArea",
};

/// Whether objects of type `t` carry crew: ships have maximumCrew,
/// stations only crewCost (their starting crew).
pub fn hasCrew(t: *const sim.types.ObjectType) bool {
    return t.max_crew > 0 or t.costs.crew > 0;
}

/// The system rows in layout order (infosystem0..4; g_IconToEnum).
pub const info_systems = [_]sim.types.Subsystem{ .sensors, .shield_generator, .weapons, .engines, .life_support };

/// One system row: its icon and its health in percent, coloured as
/// SystemText::GetCurrentColor (0x4ec870) does. Green while the system
/// works, whatever its health; red while it is down and being repaired
/// (more than 1% and less than all of it missing); grey when it is down
/// without damage (switched off, disabled by a special weapon), on a
/// crewless craft, or missing.
pub fn drawInfoSystem(hd: *render.hud.Hud, u: *const render.ui.Ui, e: *const sim.Entity, t: *const sim.types.ObjectType, panel: render.ui.Rect, k: InfoKeys, i: usize) void {
    const green = [4]f32{ 0.3, 1, 0.35, 1 };
    const grey = [4]f32{ 0.2, 0.2, 0.2, 1 };
    const red = [4]f32{ 1, 0.25, 0.2, 1 };
    const si = @backingInt(info_systems[i]);
    // A planet has shield generator hit points but no shields until its
    // shield is built: the game shows that row as a grey 0 until then.
    const no_shield = t.kind == .planet and info_systems[i] == .shield_generator and !e.planet_shield;
    const max = if (no_shield) 0 else t.subsystems[si];
    const pct = if (max > 0) e.systems[si] / max * 100 else 0;
    const c: [4]f32 = blk: {
        if (max <= 0) break :blk grey;
        const down = e.disabled(info_systems[i]) or e.crewless();
        if (!down) break :blk green;
        // Craft::mComputeRepairLeft (0x4c8ca0): the part still missing,
        // 0 for a system that is up.
        const left = if (e.disabled(info_systems[i])) @max(max - e.systems[si], 0) / max else 0;
        break :blk if (left > 0.01 and left < 1) red else if (left == 0) grey else green;
    };
    var kb: [32]u8 = undefined;
    if (hd.rect(std.fmt.bufPrint(&kb, "{s}{d}", .{ k.sys_icon, i }) catch return)) |r| {
        var sb: [32]u8 = undefined;
        _ = hd.drawSprite(u, std.fmt.bufPrint(&sb, "infosystem.{d}", .{i}) catch return, offset(panel, r), c);
    }
    if (hd.rect(std.fmt.bufPrint(&kb, "{s}{d}", .{ k.sys, i }) catch return)) |r| {
        var vb: [16]u8 = undefined;
        hd.text(u, 22, panel.x + r.x, panel.y + r.y - 1, c, std.fmt.bufPrint(&vb, "{d:.0}", .{pct}) catch return);
    }
}

pub fn drawInfoSingle(hd: *render.hud.Hud, u: *const render.ui.Ui, e: *const sim.Entity, t: *const sim.types.ObjectType, panel: render.ui.Rect, team: [3]f32, k: InfoKeys) void {
    // Planets, resource moons and stations still being built have their
    // own, shorter displays (ShipDisplay::DisplaySingleObject 0x4f3770).
    if (drawInfoSpecial(hd, u, e, t, panel)) return;
    const green = [4]f32{ 0.3, 1, 0.35, 1 };
    if (hd.rect(k.wire)) |r| wireframe(hd, u, e, t, offset(panel, r));
    const hull = if (t.max_health > 0) e.health / t.max_health else 0;
    if (hd.rect(k.shield)) |r| bar(hd, u, offset(panel, r), hull, hullColor(hull));
    // Layout order: sensors, shield generator, weapons, engines, life support.
    for (0..info_systems.len) |i| drawInfoSystem(hd, u, e, t, panel, k, i);
    const extra = [_]struct { []const u8, []const u8, []const u8, ?f32 }{
        .{ k.crew_icon, "crew_amt", k.crew, if (hasCrew(t)) e.crew else null },
        .{ k.officers_icon, "officers", k.officers, if (t.costs.officers > 0) t.costs.officers else null },
        // EnergyText: a whole percent of the most special energy.
        .{ k.energy_icon, "energy_amt", k.energy, if (t.max_special_energy > 0) @floor(std.math.clamp(e.special_energy / t.max_special_energy, 0, 1) * 100) else null },
    };
    // Crew in its status colour (the race's crewYellowStatus and
    // crewRedStatus fractions of a full crew).
    const crew_colour: [4]f32 = switch (state.map.?.world.crewStatus(e)) {
        .green => green,
        .yellow => .{ 1, 0.85, 0.2, 1 },
        .red => .{ 1, 0.25, 0.2, 1 },
    };
    for (extra, 0..) |x, xi| {
        const v = x[3] orelse continue;
        const c = if (xi == 0) crew_colour else green;
        if (hd.rect(x[0])) |r| _ = hd.drawSprite(u, x[1], offset(panel, r), c);
        if (hd.rect(x[2])) |r| {
            var vb: [16]u8 = undefined;
            hd.text(u, 22, panel.x + r.x, panel.y + r.y - 1, c, std.fmt.bufPrint(&vb, "{d:.0}", .{v}) catch continue);
        }
    }
    // Race emblem (RaceIcon::Render): sprite "<race>_icon" from
    // gui_global.spr, tinted with the unit's team colour. The unit's
    // current race ([obj+0xfc]): a captured one shows its captors'.
    if (e.race().len > 0) if (k.race) |rk| if (hd.rect(rk)) |r| {
        var nb: [40]u8 = undefined;
        if (std.fmt.bufPrint(&nb, "{s}_icon", .{e.race()})) |name| {
            _ = hd.drawSprite(u, std.ascii.lowerString(nb[0..name.len], name), offset(panel, r), .{ team[0], team[1], team[2], 1 });
        } else |_| {}
    };
    // Name and class in magenta, as the game shows them. The name comes
    // from the type's list (possibleCraftNames), fixed per unit.
    const magenta = [4]f32{ 1, 0.2, 1, 1 };
    if (t.craft_names.len > 0) if (hd.rect(k.name)) |r| {
        hd.text(u, 24, panel.x + r.x, panel.y + r.y - 2, magenta, sim.shipName(e));
    };
    if (hd.rect(k.class)) |r| hd.text(u, 24, panel.x + r.x, panel.y + r.y - 2, magenta, if (t.unit_name.len > 0) t.unit_name else e.odf);
    // Freighters and cargo ships: what they carry and how full they are.
    drawInfoCargo(hd, u, e, t, panel);
    // The construction bar: an object being built, or a construction
    // ship (empty while it has no station to build), as in the game.
    const constructor = t.build_items.len > 0 and e.movement.canMove();
    if (!e.complete() or constructor) if (hd.rect("infoSingleConstructionArea")) |r| {
        const frac = if (!e.complete()) e.construction else if (e.job) |j| if (j.station) |sid| blk: {
            break :blk if (stationProgress(sid)) |f| f else 0;
        } else 0 else 0;
        constructionBar(hd, u, offset(panel, .{ .x = r.x, .y = r.y + 4, .w = r.w, .h = 12 }), frac);
    };
}

/// The colour of each resource's bars (ResourceComponent::
/// s_ResourceColor, set up at 0x50a1a0), by `Cargo`.
pub const resource_colours = [4][3]f32{
    .{ 1, 1, 1 }, // dilithium
    .{ 1, 1, 0 }, // latinum
    .{ 0.8, 0.8, 0.8 }, // metal
    .{ 1, 0, 0 }, // biomatter
};

/// A pill bar from a layout sprite key: the whole sprite in `off`, the
/// filled part in `on` (StandardBar::Render).
pub fn spriteBar(hd: *render.hud.Hud, u: *const render.ui.Ui, sprite_key: []const u8, fallback: []const u8, area: render.ui.Rect, frac: f32, off: [3]f32, on: [3]f32) void {
    const name = spriteKey(hd, sprite_key, fallback);
    if (!hd.drawSprite(u, name, area, .{ off[0], off[1], off[2], 1 })) {
        bar(hd, u, area, frac, .{ on[0], on[1], on[2], 1 });
        return;
    }
    _ = hd.drawSpritePart(u, name, area, frac, .{ on[0], on[1], on[2], 1 });
}

/// The single-object display for what is not an ordinary unit, as
/// ShipDisplay::DisplaySingleObject (0x4f3770) shows it; false for
/// anything else. Each shows the wireframe icon and the class text, plus:
///
/// - a planet: its name, the PopulationText (infoSingleCaptainTextArea:
///   "<PLANET_POPULATION> <level>(<population>)" if colonizable, else
///   PLANET_UNINHABITABLE; 0x4f6600) and the PlanetaryMetalBar
///   (infoSinglePlanetMetalBarArea, the dilithium bar's sprite, metal
///   left of the planet's metal, biomatter for Species 8472; 0x4f5520);
/// - a resource moon or field (not a craft, with resources): the
///   CargoBar (infoSingleDilithiumBarArea: what is left of the total, in
///   its first resource's colour; 0x4f4810);
/// - a station under construction (a ConstructionObject until done): the
///   construction bar only.
pub fn drawInfoSpecial(hd: *render.hud.Hud, u: *const render.ui.Ui, e: *const sim.Entity, t: *const sim.types.ObjectType, panel: render.ui.Rect) bool {
    const k = info_single_keys;
    const magenta = [4]f32{ 1, 0.2, 1, 1 };
    const planet = t.kind == .planet;
    const resource = !planet and t.resource != null and !t.movement.canMove();
    const building = !planet and !e.complete() and !t.movement.canMove();
    if (!planet and !resource and !building) return false;
    if (hd.rect(k.wire)) |r| wireframe(hd, u, e, t, offset(panel, r));
    if (hd.rect(k.class)) |r| hd.text(u, 24, panel.x + r.x, panel.y + r.y - 2, magenta, if (t.unit_name.len > 0) t.unit_name else e.odf);
    if (building) {
        if (hd.rect("infoSingleConstructionArea")) |r| constructionBar(hd, u, offset(panel, .{ .x = r.x, .y = r.y + 4, .w = r.w, .h = 12 }), e.construction);
        return true;
    }
    if (planet) {
        if (t.craft_names.len > 0) if (hd.rect(k.name)) |r| {
            hd.text(u, 24, panel.x + r.x, panel.y + r.y - 2, magenta, sim.shipName(e));
        };
        if (hd.rect("infoSingleCaptainTextArea")) |r| {
            var buf: [128]u8 = undefined;
            const text = if (t.colonizable) blk: {
                // Planet::GetPopulationKey: s_populationKeys by level.
                const keys = [_][]const u8{ "PLANET_UNPOPULATED", "PLANET_SPARSE", "PLANET_LIGHT", "PLANET_MEDIUM", "PLANET_HEAVY" };
                const fallback = [_][]const u8{ "Unpopulated", "Sparse", "Light", "Medium", "Heavy" };
                var level: usize = 0;
                if (e.population > 0) {
                    level = 1;
                    for (2..5) |i| if (state.pop_levels[i] > 0 and e.population >= state.pop_levels[i]) {
                        level = i;
                    };
                }
                break :blk std.fmt.bufPrint(&buf, "{s} {s}({d:.0})", .{ uiString("PLANET_POPULATION", "Population"), uiString(keys[level], fallback[level]), @floor(e.population) }) catch "";
            } else uiString("PLANET_UNINHABITABLE", "Uninhabitable");
            hd.text(u, 24, panel.x + r.x, panel.y + r.y - 2, magenta, text);
        }
        if (t.resource) |res| if (hd.rect("infoSinglePlanetMetalBarArea")) |r| {
            const c8472 = std.ascii.eqlIgnoreCase(state.map.?.player_race, "species8472");
            const cargo: sim.types.Cargo = if (c8472) .biomatter else .metal;
            const ci = @backingInt(cargo);
            const max = res.amounts[ci];
            const frac: f32 = if (res.infinite) 1 else if (max > 0) e.left[ci] / max else 0;
            const off = hd.colour("infoSinglePlanetMetalBarDisableColor", .{ 0.3, 0.3, 0.3 });
            const on = if (c8472) resource_colours[ci] else hd.colour("infoSinglePlanetMetalBarColor", resource_colours[ci]);
            const area = offset(panel, r);
            // ShipDisplay's constructor (0x4f0dea) loads this bar's sprite
            // with the key infoSingleDilithiumBar ("large_metal_bar" only
            // as the default): the dilithium bar's image, in the planet
            // metal bar's colours. The sprite file's own large_metal_bar
            // area of the texture is empty.
            spriteBar(hd, u, "infoSingleDilithiumBar", "large_metal_bar", area, frac, off, on);
            // PlanetaryMetalBar::GetTooltip (0x4f55a0): GUI_SD_BAR_PLANET,
            // the amount left, GUI_SD_BAR_METAL_LEFT (BIOMATTER for 8472).
            var tb: [160]u8 = undefined;
            const tip = std.fmt.bufPrint(&tb, "{s} {d:.0} {s}", .{
                uiString("GUI_SD_BAR_PLANET", "Planet has"),
                @floor(e.left[ci]),
                if (c8472) uiString("GUI_SD_BAR_BIOMATTER_LEFT", "biomatter left") else uiString("GUI_SD_BAR_METAL_LEFT", "metal left"),
            }) catch "";
            barTooltip(hd, u, area, 40, tip);
        };
        // Like any craft, a planet with crew shows it, and a colonised one
        // its colonists' race emblem in their team colour.
        const green_crew = [4]f32{ 0.3, 1, 0.35, 1 };
        if (e.crew > 0 or e.colonized_by >= 0) {
            if (hd.rect(k.crew_icon)) |r| _ = hd.drawSprite(u, "crew_amt", offset(panel, r), green_crew);
            if (hd.rect(k.crew)) |r| {
                var vb: [16]u8 = undefined;
                hd.text(u, 22, panel.x + r.x, panel.y + r.y - 1, green_crew, std.fmt.bufPrint(&vb, "{d:.0}", .{@floor(e.crew)}) catch "");
            }
        }
        if (e.colonized_by >= 0) if (k.race) |rk| if (hd.rect(rk)) |r| {
            const m = &state.map.?;
            const race = teamRace(m, e.colonized_by);
            const tc = m.team_rgb[@intCast(std.math.clamp(e.colonized_by, 0, sim.economy.max_teams - 1))];
            var nb: [40]u8 = undefined;
            if (race.len > 0) if (std.fmt.bufPrint(&nb, "{s}_icon", .{race})) |name| {
                _ = hd.drawSprite(u, std.ascii.lowerString(nb[0..name.len], name), offset(panel, r), .{ tc[0], tc[1], tc[2], 1 });
            } else |_| {};
        };
        // A colonised planet also shows its first two systems (sensors
        // and shield generator), the officers and the construction bar
        // (DisplaySingleObject 0x4f3872, when Planet +0xec is set).
        if (e.colonized_by >= 0) {
            for (0..2) |i| drawInfoSystem(hd, u, e, t, panel, k, i);
            const green = [4]f32{ 0.3, 1, 0.35, 1 };
            if (hd.rect(k.officers_icon)) |r| _ = hd.drawSprite(u, "officers", offset(panel, r), green);
            if (hd.rect(k.officers)) |r| {
                var vb: [16]u8 = undefined;
                hd.text(u, 22, panel.x + r.x, panel.y + r.y - 1, green, std.fmt.bufPrint(&vb, "{d:.0}", .{t.costs.officers}) catch "");
            }
            // The bar shows the shield being built (the planet's queue).
            const frac: f32 = if (e.queue[0]) |q| (if (q.build_time > 0) std.math.clamp(e.build_progress / q.build_time, 0, 1) else 0) else 0;
            if (hd.rect("infoSingleConstructionArea")) |r| constructionBar(hd, u, offset(panel, .{ .x = r.x, .y = r.y + 4, .w = r.w, .h = 12 }), frac);
        }
        return true;
    }
    // Resource moons and fields.
    const res = t.resource.?;
    var total: f32 = 0;
    var left: f32 = 0;
    var first: ?usize = null;
    for (res.amounts, 0..) |amt, i| if (amt > 0) {
        if (first == null) first = i;
        total += amt;
        left += e.left[i];
    };
    if (hd.rect("infoSingleDilithiumBarArea")) |r| {
        const frac: f32 = if (res.infinite) 1 else if (total > 0) left / total else 0;
        const off = hd.colour("infoSingleDilithiumBarDisableColor", .{ 0.5, 0.5, 0.5 });
        const area = offset(panel, r);
        spriteBar(hd, u, "infoSingleDilithiumBar", "large_dilithium_bar", area, frac, off, resource_colours[first orelse 0]);
        // CargoBar::GetTooltip (0x4f4940): an endless moon
        // GUI_SD_BAR_DLTH_INF; a moon GUI_SD_BAR_DLTH_MOON, the dilithium
        // left, GUI_SD_BAR_DLTH_LEFT; a latinum nebula GUI_SD_BAR_LATINUM,
        // the latinum left, GUI_SD_BAR_LAT_LEFT.
        var tb: [160]u8 = undefined;
        const latinum = first != null and first.? == @backingInt(sim.types.Cargo.latinum);
        const tip = if (res.infinite and !latinum)
            uiString("GUI_SD_BAR_DLTH_INF", "Infinite dilithium")
        else if (latinum)
            std.fmt.bufPrint(&tb, "{s} {d:.0} {s}", .{ uiString("GUI_SD_BAR_LATINUM", "Nebula has"), @floor(e.left[@backingInt(sim.types.Cargo.latinum)]), uiString("GUI_SD_BAR_LAT_LEFT", "latinum left") }) catch ""
        else
            std.fmt.bufPrint(&tb, "{s} {d:.0} {s}", .{ uiString("GUI_SD_BAR_DLTH_MOON", "Moon has"), @floor(e.left[@backingInt(sim.types.Cargo.dilithium)]), uiString("GUI_SD_BAR_DLTH_LEFT", "dilithium left") }) catch "";
        barTooltip(hd, u, area, 41, tip);
    }
    return true;
}

pub fn drawInfoCargo(hd: *render.hud.Hud, u: *const render.ui.Ui, e: *const sim.Entity, t: *const sim.types.ObjectType, panel: render.ui.Rect) void {
    const freighter = t.miner != null;
    if (!freighter and !t.cargo_ship) return;
    const Kind = struct { key: []const u8, fallback: []const u8, colour: [3]f32 };
    const crew_kind: Kind = .{ .key = "GUI_SD_CARGO_CREW", .fallback = "Crew", .colour = .{ 0, 1, 0 } };
    const kinds = [4]Kind{
        .{ .key = "GUI_SD_CARGO_DILITHIUM", .fallback = "Dilithium", .colour = resource_colours[0] },
        .{ .key = "GUI_SD_CARGO_LATINUM", .fallback = "Latinum", .colour = resource_colours[1] },
        .{ .key = "GUI_SD_CARGO_METAL", .fallback = "Metal", .colour = resource_colours[2] },
        .{ .key = "GUI_SD_CARGO_BIOMATTER", .fallback = "Biomatter", .colour = resource_colours[3] },
    };
    var amount: f32 = 0;
    var capacity: f32 = 0;
    var kind: Kind = kinds[0];
    if (freighter) {
        const ci = @backingInt(e.cargo_kind);
        amount = e.cargo;
        capacity = t.miner.?.capacity[ci];
        if (capacity <= 0) for (t.miner.?.capacity) |c| {
            capacity = @max(capacity, c);
        };
        kind = kinds[ci];
    } else {
        amount = e.trade_amount;
        capacity = t.trade_capacity;
        kind = switch (e.trade_loaded) {
            .dilithium => kinds[0],
            .latinum => kinds[1],
            .metal => kinds[2],
            .crew => crew_kind,
            // Trade goods: the name the trading station gives them
            // (its cargoKey list).
            .goods => blk: {
                const key: []const u8 = if (m_world_get(e.goods_station)) |st| if (st.object_type) |stt| (if (e.goods_kind < stt.trade_goods.len) stt.trade_goods[e.goods_kind] else "") else "" else "";
                break :blk .{ .key = key, .fallback = "Goods", .colour = .{ 1, 1, 1 } };
            },
        };
    }
    const c4: [4]f32 = .{ kind.colour[0], kind.colour[1], kind.colour[2], 1 };
    if (hd.rect("infoSingleCaptainTextArea")) |r| {
        var buf: [96]u8 = undefined;
        const name = if (kind.key.len > 0) uiString(kind.key, kind.fallback) else kind.fallback;
        const text = if (amount <= 0) uiString("GUI_SD_CARGO_EMPTY", "Empty") else std.fmt.bufPrint(&buf, "{s}: {d:.0}", .{ name, @floor(amount) }) catch "";
        hd.text(u, 24, panel.x + r.x, panel.y + r.y - 2, c4, text);
    }
    if (hd.rect("infoSingleDilithiumBarArea")) |r| {
        const frac: f32 = if (capacity > 0) amount / capacity else 0;
        const off = hd.colour("infoSingleDilithiumBarDisableColor", .{ 0.5, 0.5, 0.5 });
        const area = offset(panel, r);
        spriteBar(hd, u, "infoSingleDilithiumBar", "large_dilithium_bar", area, frac, off, kind.colour);
        var tb: [160]u8 = undefined;
        const tip = std.fmt.bufPrint(&tb, "{s} {d} {s}", .{
            if (freighter) uiString("GUI_SD_BAR_FREIGHT_IS", "Freighter is") else uiString("GUI_SD_BAR_CARGO_IS", "Cargo hold is"),
            @as(i32, @intFromFloat(@floor(frac * 100 + 0.5))),
            uiString("GUI_SD_BAR_PERFULL", "% full"),
        }) catch "";
        barTooltip(hd, u, area, 42, tip);
    }
}

/// A bar's tooltip after the game's tooltip delay while the mouse is on
/// it (`area` in virtual-screen coordinates).
pub fn barTooltip(hd: *render.hud.Hud, u: *const render.ui.Ui, area: render.ui.Rect, id: u32, text: []const u8) void {
    const p0 = u.pinned(area.x + area.w / 2, area.y + area.h / 2).toWindow(area.x, area.y);
    const b: HudButton = .{ .x = p0[0], .y = p0[1], .w = area.w * u.scale, .h = area.h * u.scale, .action = .panel };
    const hot = b.contains(state.mouse[0], state.mouse[1]);
    if (hoverTime(id, hot) >= tooltipDelay(hd) and text.len > 0) drawTooltip(hd, u, &.{text});
}

/// Several units: a wireframe and hull bar each (infoMultiShipIcon_N /
/// infoMultiShipShield_N, up to 16).
pub fn drawInfoMulti(hd: *render.hud.Hud, u: *const render.ui.Ui, m: *const MapState, panel: render.ui.Rect) void {
    for (m.selection.items, 0..) |pi, i| {
        if (i >= 16) break;
        const e = &m.world.entities.items[m.placed.items[pi].entity];
        const t = e.object_type orelse continue;
        var kb: [32]u8 = undefined;
        if (hd.rect(std.fmt.bufPrint(&kb, "infoMultiShipIcon_{d}", .{i}) catch continue)) |r| {
            const at = offset(panel, r);
            wireframe(hd, u, e, t, at);
            const p0 = u.pinned(at.x + at.w / 2, at.y + at.h / 2).toWindow(at.x, at.y);
            addButton(.{ .x = p0[0], .y = p0[1], .w = at.w * u.scale, .h = at.h * u.scale, .action = .{ .portrait = e.id } });
        }
        const hull = if (t.max_health > 0) e.health / t.max_health else 0;
        if (hd.rect(std.fmt.bufPrint(&kb, "infoMultiShipShield_{d}", .{i}) catch continue)) |r| bar(hd, u, offset(panel, r), hull, hullColor(hull));
    }
}

/// The info panel's height for a selection, as the game switches it:
/// low with nothing selected, middle for one row of units (up to 8), tall
/// for two rows; each with its own frame pieces.
pub fn infoVariant(selected: usize, shipyard: bool) struct { area: []const u8, pieces: []const u8 } {
    if (shipyard) return .{ .area = "infoPanelArea_2", .pieces = "infoBackgroundPanel" };
    if (selected == 0) return .{ .area = "infoPanelArea_0", .pieces = "infoLowBackgroundPanel" };
    if (selected <= 8) return .{ .area = "infoPanelArea_1", .pieces = "infoMiddleBackgroundPanel" };
    return .{ .area = "infoPanelArea_2", .pieces = "infoBackgroundPanel" };
}
