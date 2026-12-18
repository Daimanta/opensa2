//! Building: build buttons and queues, special weapons, and station placement.

const std = @import("std");
const sokol = @import("sokol");
const sapp = sokol.app;
const armada = @import("armada");
const render = @import("render");
const math = armada.math;
const sim = armada.sim;
const state = &@import("state.zig").state;
const MapState = @import("state.zig").MapState;
const groundPoint = @import("input.zig").groundPoint;
const hudButtonAt = @import("hud.zig").hudButtonAt;
const modelColour = @import("models.zig").modelColour;
const modelFor = @import("models.zig").modelFor;
const pickShip = @import("input.zig").pickShip;
const selectTeam = @import("select.zig").selectTeam;
const spriteTexture = @import("effects.zig").spriteTexture;
const stationFrame = @import("frame.zig").stationFrame;
const toRender = @import("frame.zig").toRender;

/// Queues build item `n` at the single selected builder.
/// Number key n: the n-th build button shown (impossible items are not
/// shown, so later ones move up).
pub fn buildShown(n: usize) void {
    const m = &(state.map orelse return);
    if (m.selection.items.len != 1 and yardGroup(m) == null) return buildItem(n);
    const e = m.world.entities.items[m.placed.items[m.selection.items[0]].entity];
    const t = e.object_type orelse return;
    var shown: usize = 0;
    for (t.build_items, 0..) |item, i| {
        if (!m.world.techPossible(sim.World.builderTeam(&e), item)) continue;
        if (shown == n) return buildItem(i);
        shown += 1;
    }
}

pub fn buildItem(n: usize) void {
    if (state.map == null) return;
    const m = &state.map.?;
    if (m.selection.items.len != 1) {
        if (yardGroup(m)) |lead| return buildInGroup(m, lead, n);
        selectTeam(1);
        return;
    }
    const e = m.world.entities.items[m.placed.items[m.selection.items[0]].entity];
    const t = e.object_type orelse return;
    if (n >= t.build_items.len) return;
    // Empty button (PopupPaletteImp::mProcessKeyboardInput also asks
    // TechnologyTree::Possible).
    if (!m.world.techPossible(sim.World.builderTeam(&e), t.build_items[n])) return;
    // A greyed (not yet available) item does nothing either
    // (PopupPaletteImp::mProcessKeyboardInput asks TechnologyTree::
    // Available).
    if (!m.world.techAllows(sim.World.builderTeam(&e), t.build_items[n])) {
        state.build_message = "not available yet";
        return;
    }
    // A pod being researched is greyed out and does nothing.
    if (state.types.get(t.build_items[n])) |bt| {
        if (bt.research_pod and e.queues(bt)) return;
    } else |_| {}
    // Construction ships, and embryos growing into a station
    // (Evolver::GetAction), build where the player puts it.
    const at_site = if (state.types.get(t.build_items[n])) |bt| sim.World.evolvesAtSite(t, bt) else |_| false;
    if (e.movement.canMove() and (!sim.World.buildsInPlace(t) or at_site)) {
        if (at_site and (e.queueLen() > 0 or e.job != null)) {
            state.build_message = "build queue full";
            return;
        }
        state.placing = .{ .builder = e.id, .item = t.build_items[n] };
        state.build_message = "";
        return;
    }
    queueWithMessage(m, e.id, t.build_items[n]);
}

pub fn queueWithMessage(m: *MapState, id: u32, item: []const u8) void {
    m.world.queueBuild(&state.types, id, item) catch |err| {
        state.build_message = switch (err) {
            error.CannotAfford => "cannot afford that",
            error.QueueFull => "build queue full",
            error.NotBuildable => "cannot build that here",
            error.NotABuilder => "not a builder",
            error.Locked => "requirements not met (tech tree)",
            error.OutOfMemory => "out of memory",
        };
        return;
    };
    state.build_message = "";
}

/// Several of the player's finished production facilities of one type
/// selected (an opensa2 addition, not in the original): the first of
/// them, which the build menu and the rally point stand for.
pub fn yardGroup(m: *MapState) ?*sim.Entity {
    if (m.selection.items.len < 2) return null;
    var lead: ?*sim.Entity = null;
    for (m.selection.items) |sel| {
        const e = &m.world.entities.items[m.placed.items[sel].entity];
        if (e.team != 1 or !e.alive or !e.complete()) return null;
        const t = e.object_type orelse return null;
        if (t.build_items.len == 0 or t.kind == .planet) return null;
        if (m.placed.items[sel].mobile and !sim.World.buildsInPlace(t)) return null;
        if (lead) |l| {
            if (l.object_type != e.object_type) return null;
        } else lead = e;
    }
    return lead;
}

/// Build item `n` with several facilities selected: into the queue that
/// finishes soonest (the build times waiting, less the current item's
/// progress); nothing when every queue is full.
pub fn buildInGroup(m: *MapState, lead: *sim.Entity, n: usize) void {
    const t = lead.object_type orelse return;
    if (n >= t.build_items.len) return;
    const item = t.build_items[n];
    const owner = sim.World.builderTeam(lead);
    if (!m.world.techPossible(owner, item)) return;
    if (!m.world.techAllows(owner, item)) {
        state.build_message = "not available yet";
        return;
    }
    const bt = state.types.get(item) catch return;
    var best: ?u32 = null;
    var best_left: f32 = std.math.inf(f32);
    for (m.selection.items) |sel| {
        const e = &m.world.entities.items[m.placed.items[sel].entity];
        if (e.queueLen() >= sim.max_queue) continue;
        if (bt.research_pod and e.queues(bt)) continue;
        var left: f32 = 0;
        for (e.queue, 0..) |q, k| if (q) |qt| {
            left += qt.build_time;
            if (k == 0) left -= e.build_progress;
        };
        if (left < best_left) {
            best_left = left;
            best = e.id;
        }
    }
    const id = best orelse {
        state.build_message = "all build queues full";
        return;
    };
    queueWithMessage(m, id, item);
}

/// Whose special weapons the palette shows: the single selected object,
/// or, with several selected, the first when they are all the player's,
/// complete and of one type with the same assimilated weapon (so the
/// specials line up). Null otherwise.
pub fn specialLead(m: *MapState) ?*sim.Entity {
    if (m.selection.items.len == 0) return null;
    const first = &m.world.entities.items[m.placed.items[m.selection.items[0]].entity];
    if (m.selection.items.len == 1) return first;
    for (m.selection.items) |sel| {
        const e = &m.world.entities.items[m.placed.items[sel].entity];
        if (e.team != 1 or !e.alive or !e.complete()) return null;
        if (e.object_type == null or e.object_type != first.object_type) return null;
        if (!std.ascii.eqlIgnoreCase(e.extra_odf, first.extra_odf) or e.extra_index != first.extra_index) return null;
    }
    return first;
}

/// Shift+1-8: special weapon n of the selected ship, or of every ship of
/// a same-type selection (specialLead), aimed at the object under the
/// mouse. A message only when none of them could.
pub fn useSpecial(n: usize) void {
    if (state.map == null) return;
    const m = &state.map.?;
    const lead = specialLead(m) orelse return;
    const target: ?u32 = if (pickShip(m)) |i| m.world.entities.items[m.placed.items[i].entity].id else null;
    // Location-aimed specials take the point under the mouse in empty space.
    const point: ?[3]f32 = if (target == null) (if (groundPoint(lead.position[1])) |g| toRender(g) else null) else null;
    var failed: ?sim.World.SpecialError = null;
    var any = false;
    for (m.selection.items) |sel| {
        const id = m.world.entities.items[m.placed.items[sel].entity].id;
        if (m.world.commandSpecial(id, n, target, point)) |_| {
            any = true;
        } else |err| {
            if (failed == null) failed = err;
        }
    }
    if (any) {
        state.build_message = "";
        return;
    }
    if (failed) |err| {
        state.build_message = switch (err) {
            error.NoSuchSpecial => "no such special weapon",
            error.Unsupported => "that special weapon is not implemented yet",
            error.NotReady => "special weapon not ready",
            error.NoEnergy => "not enough special energy",
            error.NeedsTarget => "point at a target first",
            error.OutOfRange => "target out of range",
        };
    }
}

pub fn cancelBuild() void {
    if (state.map == null) return;
    const m = &state.map.?;
    if (m.selection.items.len != 1) return;
    m.world.cancelBuild(m.world.entities.items[m.placed.items[m.selection.items[0]].entity].id);
}

/// While a station is being placed: its model as a ghost under the mouse,
/// green where it can be built, red where not (locked or unaffordable).
/// The placement grid for this frame (rebuilt every half second while a
/// station is being placed; dropped otherwise).
pub fn placementGrid(m: *MapState) ?*const sim.placement.Grid {
    if (state.placing == null) {
        if (state.placement_grid) |*g| g.deinit();
        state.placement_grid = null;
        return null;
    }
    state.placement_age -= @floatCast(sapp.frameDuration());
    if (state.placement_grid == null or state.placement_age <= 0) {
        if (state.placement_grid) |*g| g.deinit();
        state.placement_grid = m.world.placementGrid(state.gpa) catch null;
        state.placement_age = 0.5;
    }
    return if (state.placement_grid) |*g| g else null;
}

/// Whether station `item` fits at game point `site`.
/// Where a station placed at `at` (game coordinates) goes, its heading
/// and whether it may: planet bases go into orbit of the planet under
/// the mouse (PlanetMiningBaseClass::GetRealBuildPosition 0x4a9e10,
/// CanPlaceHere 0x4a9cf0); other stations where clicked, on a clear
/// footprint.
pub const Spot = struct { site: [3]f32, heading: f32 = 0, fits: bool };

pub fn placementSpot(m: *MapState, item: []const u8, at: [3]f32) Spot {
    const t = state.types.get(item) catch return .{ .site = at, .fits = false };
    if (t.planet_base) {
        // On the planet's side facing the construction ship.
        const builder = if (state.placing) |pl| m.world.get(pl.builder) else null;
        const from = if (builder) |b| b.position else at;
        const ps = m.world.planetBaseSite(at, from) orelse return .{ .site = at, .fits = false };
        return .{ .site = ps.site, .heading = ps.angle, .fits = ps.ok };
    }
    // ConstructionRig::GetAction: not where the player has never looked
    // (Scanner::IsShrouded).
    const seen = !m.world.fog or state.minimap.exploredAt(m, toRender(at));
    return .{ .site = at, .fits = seen and placementClear(m, item, at) };
}

pub fn placementClear(m: *MapState, item: []const u8, site: [3]f32) bool {
    const t = state.types.get(item) catch return false;
    const g = placementGrid(m) orelse return true;
    const builder = if (state.placing) |pl| pl.builder else 0;
    return m.world.canPlace(g, t, site, builder);
}

/// While placing: the blocked placement cells the player has explored
/// ("footprint" sprite; PlaceholderFeature::RenderFootprints 0x473930),
/// near the camera.
pub fn drawPlacementCells(m: *MapState, view_proj: math.Mat4) void {
    const g = placementGrid(m) orelse return;
    const st = spriteTexture("footprint") orelse return;
    const look = state.camera.target;
    const reach: f32 = 6000;
    const near = g.cells(.{ .x0 = look[0] - reach, .z0 = -look[2] - reach, .x1 = look[0] + reach, .z1 = -look[2] + reach });
    const s = g.cfg.grid_size;
    var cz = near[1];
    while (cz <= near[3]) : (cz += 1) {
        var cx = near[0];
        while (cx <= near[2]) : (cx += 1) {
            if (!g.isBlocked(cx, cz)) continue;
            const c = g.cellCorner(cx, cz);
            if (!state.minimap.exploredAt(m, toRender(.{ c[0] + s / 2, 0, c[1] + s / 2 }))) continue;
            drawGroundRect(view_proj, .{ .x0 = c[0], .z0 = c[1], .x1 = c[0] + s, .z1 = c[1] + s }, st.tex, st.uv, .{ 1, 1, 1, 1 });
        }
    }
}

/// The player's construction ships' chosen sites, until building starts
/// (ConstructionRig::Render 0x4af9b0): the station's model, lit, in the
/// team's colour and half see-through (PlaceHolderInstance), with a height
/// post (PlaceholderFeature::sRenderInternal 0x473aa0).
pub fn drawBuildSites(m: *MapState, view_proj: math.Mat4) void {
    for (m.world.entities.items) |*e| {
        if (!e.alive or e.team != 1) continue;
        const j = e.job orelse continue;
        if (j.station != null) continue;
        const model = modelFor(j.object_type.odf) orelse continue;
        const gpu = &(model.gpu orelse continue);
        const at = toRender(j.site);
        var light = m.light;
        light.team = modelColour(m, e);
        light.time = state.anim_time;
        light.opacity = 0.5;
        const matrix = math.mul(stationFrame(j.site, if (j.orbit) |ob| ob.angle else 0), math.scaling(model.scale));
        state.renderer.drawModel(gpu, view_proj, matrix, model.chain_matrices, light, .additive);
        if (@abs(at[1]) >= 0.5) {
            const post: math.Mat4 = .{ 1, 0, 0, 0, 0, at[1], 0, 0, 0, 0, 1, 0, at[0], 0, at[2], 1 };
            state.renderer.drawLines(if (at[1] > 0) &state.post_up else &state.post_down, math.mul(view_proj, post));
        }
    }
}

/// A sprite lying on the grid plane over game rectangle `r`.
pub fn drawGroundRect(view_proj: math.Mat4, r: sim.placement.Rect, tex: render.renderer.Texture, uv: [4]f32, tint: [4]f32) void {
    state.renderer.drawQuad(view_proj, .{
        toRender(.{ r.x0, 0, r.z0 }),
        toRender(.{ r.x1, 0, r.z0 }),
        toRender(.{ r.x1, 0, r.z1 }),
        toRender(.{ r.x0, 0, r.z1 }),
    }, tex, uv, tint);
}

pub fn drawPlacementGhost(m: *MapState, view_proj: math.Mat4) void {
    const pl = state.placing orelse return;
    drawPlacementCells(m, view_proj);
    if (hudButtonAt(state.mouse[0], state.mouse[1]) != null) return;
    const at = groundPoint(0) orelse return;
    const t = state.types.get(pl.item) catch return;
    const spot = placementSpot(m, pl.item, toRender(at));
    const site = spot.site;
    const fits = spot.fits;
    // The footprint: valid_build or invalid_build under the station.
    if (spriteTexture(if (fits) "valid_build" else "invalid_build")) |st| {
        drawGroundRect(view_proj, sim.placement.footprint(t, site).grow(t.footprint_buffer), st.tex, st.uv, .{ 1, 1, 1, 1 });
    }
}

/// While placing: the station itself as the build-site placeholder: lit,
/// in the team's colour, half see-through. cOverViewImp::Simulate
/// (0x51ee90) hands the PlaceholderFeature the class, the build position
/// and the construction ship's colour every frame; validity shows only in
/// the footprint (drawPlacementGhost).
pub fn drawPlacementModel(m: *MapState, view_proj: math.Mat4) void {
    const pl = state.placing orelse return;
    if (hudButtonAt(state.mouse[0], state.mouse[1]) != null) return;
    const model = modelFor(pl.item) orelse return;
    const gpu = &(model.gpu orelse return);
    const at = groundPoint(0) orelse return;
    const spot = placementSpot(m, pl.item, toRender(at));
    const site = spot.site;
    const builder = m.world.get(pl.builder) orelse return;
    var light = m.light;
    light.team = modelColour(m, builder);
    light.time = state.anim_time;
    light.opacity = 0.5;
    const matrix = math.mul(stationFrame(site, spot.heading), math.scaling(model.scale));
    state.renderer.drawModel(gpu, view_proj, matrix, model.chain_matrices, light, .additive);
}
