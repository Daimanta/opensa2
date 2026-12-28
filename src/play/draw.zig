//! Drawing the world: objects, nebulae and their light, fog of war, posts.

const std = @import("std");
const armada = @import("armada");
const render = @import("render");
const math = armada.math;
const sim = armada.sim;
const state = &@import("state.zig").state;
const damage_groups = @import("effects.zig").damage_groups;
const MapState = @import("state.zig").MapState;
const ModelEntry = @import("state.zig").ModelEntry;
const NebulaCull = @import("state.zig").NebulaCull;
const Placed = @import("state.zig").Placed;
const cocoonOf = @import("effects.zig").cocoonOf;
const cursorName = @import("hud.zig").cursorName;
const cutsceneFade = @import("cutscene.zig").cutsceneFade;
const damaged = @import("effects.zig").damaged;
const deathOf = @import("effects.zig").deathOf;
const drawAsteroidFields = @import("asteroids.zig").drawAsteroidFields;
const drawBees = @import("effects.zig").drawBees;
const billboardOf = @import("effects.zig").billboardOf;
const drawBillboardEffect = @import("effects.zig").drawBillboardEffect;
const drawBlackHoleFx = @import("effects.zig").drawBlackHoleFx;
const drawBuildSites = @import("build.zig").drawBuildSites;
const drawChunks = @import("effects.zig").drawChunks;
const drawCocoon = @import("effects.zig").drawCocoon;
const drawCombat = @import("effects.zig").drawCombat;
const drawEffectArt = @import("effects.zig").drawEffectArt;
const drawExplosion = @import("effects.zig").drawExplosion;
const drawPlacementGhost = @import("build.zig").drawPlacementGhost;
const drawPlacementModel = @import("build.zig").drawPlacementModel;
const drawPods = @import("effects.zig").drawPods;
const drawSelection = @import("effects.zig").drawSelection;
const drawShieldFx = @import("effects.zig").drawShieldFx;
const drawSparks = @import("effects.zig").drawSparks;
const drawStorms = @import("effects.zig").drawStorms;
const drawTemporals = @import("effects.zig").drawTemporals;
const drawTractors = @import("effects.zig").drawTractors;
const drawWarpFlashes = @import("effects.zig").drawWarpFlashes;
const drawWelds = @import("effects.zig").drawWelds;
const eyeOf = @import("cutscene.zig").eyeOf;
const modelFor = @import("models.zig").modelFor;
const motionShape = @import("effects.zig").motionShape;
const pickShip = @import("input.zig").pickShip;
const pickable = @import("input.zig").pickable;
const placedPosition = @import("models.zig").placedPosition;
const playerSees = @import("minimap.zig").playerSees;
const shotPosition = @import("effects.zig").shotPosition;
const toRender = @import("frame.zig").toRender;
const updateGroupFades = @import("cutscene.zig").updateGroupFades;
const visibleFaces = @import("effects.zig").visibleFaces;

/// A nebula's point light this frame: where (render space) and its colour.
pub const NebulaLight = struct { at: math.Vec3, colour: [3]f32 };

/// The point light's range (Nebula::InitializeGeometry sets 300).
pub const nebula_light_range: f32 = 300;

/// Nebula::InitializeGeometry gives every nebula a point light, and
/// Simulate_Nebula_Lights pulses it: glow + sin(rate x t) x glow_range,
/// each channel at least 0.
pub fn collectNebulaLights(m: *const MapState) void {
    state.nebula_lights.clearRetainingCapacity();
    for (m.placed.items) |p| {
        const e = &m.world.entities.items[p.entity];
        if (!e.alive or e.hidden) continue;
        const t = e.object_type orelse continue;
        const n = t.nebula orelse continue;
        const s = @sin(n.glow_rate * state.anim_time);
        var c: [3]f32 = undefined;
        for (0..3) |i| c[i] = @max(n.glow[i] + s * n.glow_range[i], 0);
        state.nebula_lights.append(state.gpa, .{ .at = placedPosition(&p), .colour = c }) catch return;
    }
}

/// The nebula lights reaching `at`, folded into one directional light:
/// each fades linearly to nothing at the range (the engine's point-light
/// falloff is not traced), and the direction is their weighted mean.
/// Shots with a `lightColor` light what is near them: fully within
/// `lightFalloffStart`, fading out over `lightFalloffRange` times that
/// (an assumption: the ODFs give the numbers, not the formula). Added to
/// the nebula glow's directional light, from the shots' side.
pub fn shotGlowAt(m: *const MapState, at: math.Vec3, light: *render.Light) void {
    var colour = light.diffuse4;
    var dir = math.scale(light.direction4, colour[0] + colour[1] + colour[2]);
    var any = false;
    for (m.world.shots.items) |s| {
        const c = s.ordnance.light_colour orelse continue;
        const start = s.ordnance.light_falloff_start;
        const end = start * @max(s.ordnance.light_falloff_range, 1);
        const d = math.sub(toRender(shotPosition(m, s)), at);
        const dist = @sqrt(math.dot(d, d));
        if (dist >= end) continue;
        const k: f32 = if (dist <= start) 1 else 1 - (dist - start) / (end - start);
        for (0..3) |i| colour[i] += c[i] * k;
        const w = (c[0] + c[1] + c[2]) * k;
        dir = math.add(dir, if (dist > 1e-3) math.scale(d, w / dist) else .{ 0, w, 0 });
        any = true;
    }
    if (!any) return;
    light.diffuse4 = colour;
    light.direction4 = if (math.dot(dir, dir) > 1e-9) math.normalize(dir) else .{ 0, 1, 0 };
}

pub fn nebulaGlowAt(at: math.Vec3, light: *render.Light) void {
    var colour: [3]f32 = .{ 0, 0, 0 };
    var dir: math.Vec3 = .{ 0, 0, 0 };
    for (state.nebula_lights.items) |nl| {
        const d = math.sub(nl.at, at);
        const dist = @sqrt(math.dot(d, d));
        if (dist >= nebula_light_range) continue;
        const k = 1 - dist / nebula_light_range;
        for (0..3) |i| colour[i] += nl.colour[i] * k;
        const w = (nl.colour[0] + nl.colour[1] + nl.colour[2]) * k;
        dir = math.add(dir, if (dist > 1e-3) math.scale(d, w / dist) else .{ 0, w, 0 });
    }
    if (colour[0] + colour[1] + colour[2] <= 0) return;
    light.diffuse4 = colour;
    light.direction4 = if (math.dot(dir, dir) > 1e-9) math.normalize(dir) else .{ 0, 1, 0 };
}

/// Fades nebulae hidden behind nearer ones, as Nebula::sCullOccludedNebula
/// (0x4a52c0): nearest first, each nebula's visibility drops by how much
/// of its angular disc each nearer nebula covers (times that one's own
/// brightness and 0.33), eased off when the two are close in depth.
/// Below 0.61 it is not drawn; from 0.61 to 0.76 it fades in.
pub fn cullNebulae(m: *MapState, view: math.Mat4) void {
    if (m.nebulae.len == 0) return;
    // Camera position and viewing direction from the view matrix.
    const t: math.Vec3 = .{ view[12], view[13], view[14] };
    const eye: math.Vec3 = .{
        -(view[0] * t[0] + view[1] * t[1] + view[2] * t[2]),
        -(view[4] * t[0] + view[5] * t[1] + view[6] * t[2]),
        -(view[8] * t[0] + view[9] * t[1] + view[10] * t[2]),
    };
    const forward: math.Vec3 = .{ -view[2], -view[6], -view[10] };
    var buf: [1024]NebulaCull = undefined;
    var n: usize = 0;
    for (m.nebulae) |nb| {
        // Hidden (fog of war, cutscene culling): neither drawn nor
        // occluding (updateGroupFades has run).
        if (m.nebula_fade[nb.group] <= 0) continue;
        var c = nb;
        c.offset = math.sub(nb.position, eye);
        c.distance = @max(@sqrt(math.dot(c.offset, c.offset)), 1);
        c.depth = math.dot(c.offset, forward);
        // Off screen behind the camera: neither drawn nor occluding.
        if (c.depth + nb.radius < 0 or n == buf.len) continue;
        c.angle = 0.5 * nb.radius / c.distance;
        buf[n] = c;
        n += 1;
    }
    const list = buf[0..n];
    std.mem.sort(NebulaCull, list, {}, struct {
        pub fn lessThan(_: void, a: NebulaCull, b: NebulaCull) bool {
            return a.distance < b.distance;
        }
    }.lessThan);
    for (list, 0..) |*a, i| {
        var vis: f32 = 1;
        var fade: f32 = 1;
        const inv = 0.5 / a.angle;
        for (list[0..i]) |b| {
            const x = math.cross(b.offset, a.offset);
            const sep2 = math.dot(x, x) / (b.distance * b.distance * a.distance * a.distance);
            const sum = a.angle + b.angle;
            if (sep2 > sum * sum) continue;
            var o = (sum - @sqrt(sep2)) * inv;
            o = @min(o * o, 1);
            const near = b.radius * 0.25;
            const dd = a.depth - b.depth;
            if (dd < near) o *= dd / near;
            vis *= 1 - m.nebula_fade[b.group] * 0.33 * o;
            if (vis < 0.61) {
                fade = 0;
                break;
            }
        }
        if (fade > 0 and vis < 0.76) fade = (vis - 0.61) / (0.76 - 0.61);
        m.nebula_fade[a.group] *= fade;
    }
}

/// The fog of war over the map (Terrain_Geometry::Render 0x593200): the
/// minimap's fog and shroud stretched over the map at the grid's height,
/// on top of the sky and the grid and under all objects. Only in the
/// overhead view (View_Record 0), not in cutscenes.
fn drawFogPlane(m: *const MapState, view_proj: math.Mat4) void {
    if (state.hud == null) return;
    const tex = state.minimap.tex orelse return;
    const b = m.world.bounds orelse return;
    const p = toRender(.{ b[0][0], 0, b[0][2] });
    const q = toRender(.{ b[1][0], 0, b[1][2] });
    const x0 = @min(p[0], q[0]);
    const x1 = @max(p[0], q[0]);
    const z0 = @min(p[2], q[2]);
    const z1 = @max(p[2], q[2]);
    // The texture covers a square of the map's longer side.
    const span = m.radius * 2;
    const left = m.center[0] - m.radius;
    const top = m.center[2] - m.radius;
    state.renderer.drawPlane(view_proj, .{ .{ x0, 0, z1 }, .{ x1, 0, z1 }, .{ x1, 0, z0 }, .{ x0, 0, z0 } }, tex.view, .{ (x0 - left) / span, (z0 - top) / span, (x1 - left) / span, (z1 - top) / span });
}

/// The world as seen through a camera: sky, objects, effects, combat; with
/// `overlays` also the grid, selection, markers and paths (main view only).
pub fn drawWorld(m: *MapState, view: math.Mat4, view_proj: math.Mat4, sky_proj: math.Mat4, overlays: bool) void {
    if (state.show_sky) {
        const sky_view = math.rotationOnly(view);
        const sky_vp = math.mul(sky_proj, sky_view);
        // Box edge at 50,000 units; its corners stay inside the far plane.
        if (m.sky) |*sky| state.renderer.drawSky(sky, sky_vp, math.scaling(50_000 / @max(sky.radius, 1)));
        state.renderer.drawBillboards(&m.stars, sky_vp, sky_view, .additive, state.time);
    }
    // Cutscenes (cineractives) show no grid and no selection, as the game.
    const cutscene = if (state.mission) |run| run.game.presentation.cineractive else false;
    const grid_mode = if (state.overview.enabled) state.overview.grid_mode[@intFromBool(state.tactical)] else 0;
    if (overlays and !cutscene and grid_mode != 2) state.renderer.drawLines(&m.grid, view_proj);
    if (overlays and !cutscene and state.overview.enabled and !state.tactical) drawFogPlane(m, view_proj);
    updateGroupFades(m, view);
    cullNebulae(m, view);
    collectNebulaLights(m);
    if (state.show_models) for (m.placed.items) |p| drawPlaced(&p, view_proj, view, .solid);
    if (state.show_models) drawAsteroidFields(m, view_proj, view, .solid);
    if (state.show_models) drawChunks(m, view_proj, .solid);
    // Placeholders (see-through, no depth writes) go before the map's
    // sprites: alpha-tested sprites such as nebula clouds write depth and
    // would otherwise hide them.
    if (overlays and !cutscene) {
        drawPlacementModel(m, view_proj);
        drawBuildSites(m, view_proj);
    }
    if (state.show_sprites) state.renderer.drawBillboardsFaded(&m.sprites, view_proj, view, .solid, state.time, m.nebula_fade);
    if (state.show_models) for (m.placed.items) |p| drawPlaced(&p, view_proj, view, .additive);
    if (state.show_models) drawAsteroidFields(m, view_proj, view, .additive);
    if (state.show_models) drawChunks(m, view_proj, .additive);
    if (state.show_sprites) state.renderer.drawBillboardsFaded(&m.sprites, view_proj, view, .additive, state.time, m.nebula_fade);
    if (state.show_sprites) state.renderer.drawParticles(&m.particles, view_proj, view, state.time);
    if (state.show_sprites and state.show_models) for (m.placed.items) |p| if (p.local_particles) |*pt| if (m.world.entities.items[p.entity].alive) {
        state.renderer.drawParticles(pt, math.mul(view_proj, p.matrix), math.mul(view, p.matrix), state.time);
    };
    drawCombat(m, view_proj, view);
    drawSparks(m, view_proj);
    drawWarpFlashes(m, view_proj);
    if (state.show_sprites) drawEffectArt(m, view_proj, view);
    drawShieldFx(m, view_proj);
    drawWelds(m, view_proj);
    drawBees(m, view_proj);
    drawTractors(m, view_proj);
    if (!overlays) return;
    if (!cutscene) drawPlacementGhost(m, view_proj);
    drawStorms(m, view_proj);
    drawBlackHoleFx(m, view_proj);
    drawTemporals(m, view_proj);
    drawPods(m, view_proj, view);
    if (!cutscene) drawSelection(m, view_proj);
    if (!cutscene) drawWherePost(m, view_proj);
    if (overlays and !cutscene and state.overview.enabled) drawPosts(m, view_proj, grid_mode == 1);
    if (state.show_markers) state.renderer.drawLines(&m.markers, view_proj);
    if (state.show_paths) state.renderer.drawLines(&m.paths, view_proj);
}

/// PlanetInstance::mSetupAtmosphere: a colonised planet's atmosphere
/// takes on its colonists' race's `atmosphereTint` as it fills up:
/// white x (1 - f) + tint x f, f = population / the population of the
/// planet's level (Planet::GetPopFromLevel).
pub fn atmosphereTint(m: *const MapState, e: *const sim.Entity) [3]f32 {
    const white: [3]f32 = .{ 1, 1, 1 };
    // The planet's race and civilian population: a mission script's
    // SetRace / SetPlanetCivPop, else the colonists'.
    var race: []const u8 = "";
    var population = e.population;
    if (state.mission) |run| if (run.game.extra.get(e.id)) |x| {
        if (x.race) |rc| if (rc.len > 0) {
            race = rc;
        };
        if (x.civ_pop > 0) population = @floatFromInt(x.civ_pop);
    };
    if (race.len == 0 and e.colonized_by >= 0) race = teamRace(m, e.colonized_by);
    if (race.len == 0) return white;
    const t = e.object_type orelse return white;
    const level_pop = state.pop_levels[@min(t.civ_level, 4)];
    if (level_pop <= 0) return white;
    const f = std.math.clamp(population / level_pop, 0, 1);
    const tint = raceTint(race);
    return .{ 1 - f + tint[0] * f, 1 - f + tint[1] * f, 1 - f + tint[2] * f };
}

/// The race playing `team` (the map's or the skirmish's player slots).
pub fn teamRace(m: *const MapState, team: i32) []const u8 {
    if (team >= 0 and team < m.slots.len and m.slots[@intCast(team)].race.len > 0) return m.slots[@intCast(team)].race;
    if (state.skirmish) |sk| if (team >= 1 and team <= sk.players.len) return sk.players[@intCast(team - 1)].race;
    return m.player_race;
}

/// A race ODF's `atmosphereTint` (white when it has none).
pub fn raceTint(race: []const u8) [3]f32 {
    if (state.race_tints.get(race)) |c| return c;
    var c: [3]f32 = .{ 1, 1, 1 };
    if (sim.skirmish.raceOdf(race)) |odf_name| {
        if (state.odfs.resolve(state.gpa, odf_name)) |obj_const| {
            var obj = obj_const;
            defer armada.odf.deinitObject(&obj, state.gpa);
            if (obj.get("atmosphereTint")) |entry| {
                for (entry.tokens[0..@min(entry.tokens.len, 3)], 0..) |tok, i| {
                    c[i] = std.fmt.parseFloat(f32, std.mem.trimEnd(u8, tok.text, "f")) catch c[i];
                }
            }
        } else |_| {}
    }
    const key = state.gpa.dupe(u8, race) catch return c;
    state.race_tints.put(state.gpa, key, c) catch state.gpa.free(key);
    return c;
}

/// The model's animated nodes as this object plays them (its own
/// animation state: off, looping, once forward or backward since an
/// event), timed by the simulation.
pub fn entityChains(m: *const MapState, model: *const ModelEntry, e: *const sim.Entity) []const math.Mat4 {
    if (model.chains.len == 0) return model.chain_matrices;
    if (!state.animate) return model.chain_matrices;
    state.anim_scratch.resize(state.gpa, model.chains.len) catch return model.chain_matrices;
    const ticks = @as(f32, @floatFromInt(m.world.tick -| e.anim.since)) + m.alpha;
    const play: armada.animation.Play = .{
        .mode = switch (e.anim.mode) {
            .first => .first,
            .loop => .loop,
            .once => .once,
            .back => .back,
        },
        .elapsed = ticks * sim.dt,
    };
    for (state.anim_scratch.items, model.chains) |*cm, c| cm.* = c.matrixPlay(play);
    return state.anim_scratch.items;
}

pub fn drawPlaced(p: *const Placed, view_proj: math.Mat4, view: math.Mat4, phase: render.renderer.Phase) void {
    const m = &state.map.?;
    const e = &m.world.entities.items[p.entity];
    const dying = if (deathOf(p.entity)) |d| d.exploded == null and d.shown else false;
    if (!e.alive and !dying) {
        drawExplosion(m, p, e, view_proj, view, phase);
        return;
    }
    // HideObject.
    if (e.hidden) return;
    // Fog of war.
    if (!dying and !shownToPlayer(m, p.entity)) return;
    // Cutscene distance culling (models pop rather than fade).
    if (cutsceneFade(m, p.entity, eyeOf(view)) <= 0) return;
    // Nebulae that hide their contents hide other teams' ships (team 1 is
    // the viewer).
    if (e.nebula & sim.NebulaFx.hidden != 0 and e.team != 1) return;
    // Cloaked ships of other teams are invisible unless detected.
    if (!dying and !e.visibleTo(1)) return;
    var light = m.light;
    light.team = p.team;
    light.time = state.anim_time;
    // Under construction: only the faces built so far.
    if (visibleFaces(p, e)) |n| light.face_limit = n;
    // Nebulae light what is near them; their own sprites are unlit.
    if (p.model.planet == null and (if (e.object_type) |t| t.nebula == null else true)) nebulaGlowAt(placedPosition(p), &light);
    shotGlowAt(m, placedPosition(p), &light);
    // A growing embryo (Evolver::RenderInternal 0x4b1170): after the first
    // third only its cocoon is drawn.
    const cocoon = cocoonOf(e);
    if (cocoon) |c| drawCocoon(p, e, c, view_proj, light, phase);
    if (cocoon) |c| if (c.t > 1.0 / 3.0) return;
    var matrix = p.matrix;
    // Going to or out of warp, or through a wormhole: stretched or shrunk.
    var warp_flash: f32 = 0;
    if (motionShape(m, p.entity)) |shape| {
        matrix = math.mul(p.matrix, .{ shape.scale, 0, 0, 0, 0, shape.scale, 0, 0, 0, 0, shape.scale * shape.stretch, 0, 0, 0, 0, 1 });
        warp_flash = shape.flash;
    }
    _ = &warp_flash;
    if (p.model.planet) |pl| {
        // Planet::mSetRotationRate: rotationSpeed x (1 + 0.4 r), turning
        // the other way one time in ten; the atmosphere's speed factor is
        // relativeAtmosphereSpeed x (1 + 0.4 r') (Planet::InitializeGeometry).
        // Random per planet here, fixed by its index.
        var prng = std.Random.DefaultPrng.init(@as(u64, p.entity) *% 0x9e3779b97f4a7c15 +% 0x51ab);
        const r = prng.random();
        var rate = pl.rotation_speed * (1 + 0.4 * r.float(f32));
        if (r.float(f32) < 0.1) rate = -rate;
        const atmosphere = pl.atmosphere_speed * (1 + 0.4 * r.float(f32));
        const angle = rate * state.anim_time;
        matrix = math.mul(p.matrix, math.rotationY(angle));
        // PlanetInstance::mSetupAtmosphere: the shell turns back by
        // angle x speed, and swirls with the planet's own clock.
        light.atmosphere_yaw = -angle * atmosphere;
        light.atmosphere_tint = atmosphereTint(m, e);
        if (pl.turbulence) light.turbulence = state.anim_time;
    }
    // TimedHoloEffect: other teams see it as the class it is disguised as.
    if (e.disguise.len > 0 and e.team != 1) if (modelFor(e.disguise)) |dm| if (dm.gpu) |*dg| {
        state.renderer.drawModel(dg, view_proj, math.mul(matrix, math.scaling(dm.scale / @max(p.model.scale, 0.001))), dm.chain_matrices, light, phase);
        return;
    };
    state.renderer.drawModel(&p.model.gpu.?, view_proj, matrix, entityChains(m, p.model, e), light, phase);
    // Running lights and effects come with the finished station.
    if (!state.show_sprites or !e.complete()) return;
    const mvp = math.mul(view_proj, p.matrix);
    const mv = math.mul(view, p.matrix);
    if (p.local_sprites) |*bb| state.renderer.drawBillboards(bb, mvp, mv, phase, state.time);
    if (phase == .additive) if (billboardOf(m, e)) |name| drawBillboardEffect(m, p, name, view_proj);
    for (0..damage_groups) |g| if (damaged(e, g)) {
        if (p.damage_sprites[g]) |*bb| state.renderer.drawBillboards(bb, mvp, mv, phase, state.time);
        if (phase == .additive) if (p.damage_particles[g]) |*pt| state.renderer.drawParticles(pt, mvp, mv, state.time);
    };
}

/// Window pixel position of a render-space point, and its clip w.
pub fn project(view_proj: math.Mat4, p: math.Vec3, w: f32, h: f32) ?struct { x: f32, y: f32, depth: f32 } {
    const cx = view_proj[0] * p[0] + view_proj[4] * p[1] + view_proj[8] * p[2] + view_proj[12];
    const cy = view_proj[1] * p[0] + view_proj[5] * p[1] + view_proj[9] * p[2] + view_proj[13];
    const cw = view_proj[3] * p[0] + view_proj[7] * p[1] + view_proj[11] * p[2] + view_proj[15];
    if (cw <= 0) return null;
    return .{ .x = (cx / cw * 0.5 + 0.5) * w, .y = (0.5 - cy / cw * 0.5) * h, .depth = cw };
}

/// The model under the mouse, preferring the nearest to the camera.
/// Fog of war (Scanner::Set_All_Entities_Visibility): the player sees
/// their own and allied objects, whatever their scanners cover now, and
/// objects other than ships where they were last seen (Ghost; the game
/// leaves no ghosts of craft).
pub fn shownToPlayer(m: *const MapState, index: usize) bool {
    const e = &m.world.entities.items[index];
    // Cutscenes (View_Record 2): GameObject::CanUserSee shows everything
    // but fully cloaked ships; distance culling limits what is drawn
    // instead (cutsceneFade).
    if (state.mission) |run| if (run.game.presentation.cineractive) return e.visibleTo(1);
    if (playerSees(m, e)) return true;
    const t = e.object_type orelse return true;
    if (t.kind == .ship) return false;
    // A large object shows once a scanner covers any of it (the game
    // tests the cells under its bounding sphere), e.g. a planet far
    // bigger than the scanned circle next to it.
    if (state.minimap.visibleNear(m, toRender(e.position), t.radius)) return true;
    return index < m.ghosts.items.len and m.ghosts.items[index];
}

/// Shown and actually in sight now, not just remembered under the fog.
pub fn seenNow(m: *const MapState, index: usize) bool {
    if (!shownToPlayer(m, index)) return false;
    if (index >= m.ghosts.items.len or !m.ghosts.items[index]) return true;
    const e = &m.world.entities.items[index];
    if (playerSees(m, e)) return true;
    const t = e.object_type orelse return true;
    return state.minimap.visibleNear(m, toRender(e.position), t.radius);
}

/// Remembers what team 1 has seen. A large object counts as seen once a
/// scanner covers any of it (the game tests the cells under its bounding
/// sphere), not just its centre.
pub fn updateFogMemory(m: *MapState) void {
    const n = m.world.entities.items.len;
    if (m.ghosts.items.len < n) {
        const old = m.ghosts.items.len;
        m.ghosts.resize(state.gpa, n) catch return;
        @memset(m.ghosts.items[old..], false);
    }
    for (m.world.entities.items, m.ghosts.items[0..n]) |*e, *g| {
        if (g.* or !e.alive) continue;
        if (playerSees(m, e)) {
            g.* = true;
            continue;
        }
        const t = e.object_type orelse continue;
        if (t.kind == .ship) continue;
        g.* = state.minimap.visibleNear(m, toRender(e.position), t.radius);
    }
}

/// The height post under the move cursor while a move would be ordered.
pub fn drawWherePost(m: *MapState, view_proj: math.Mat4) void {
    const wp = state.where orelse return;
    const c = cursorName(m);
    if (!std.mem.eql(u8, c, "c_move") and !std.mem.eql(u8, c, "c_warp")) return;
    const base: f32 = 0;
    const h = wp[1] - base;
    if (@abs(h) < 0.5) return;
    const matrix: math.Mat4 = .{ 1, 0, 0, 0, 0, h, 0, 0, 0, 0, 1, 0, wp[0], base, wp[2], 1 };
    state.renderer.drawLines(if (h > 0) &state.post_up else &state.post_down, math.mul(view_proj, matrix));
}

/// cOverViewImp::mDrawPosts: in grid mode 1 a height post under every
/// object the player can see, else only under the one under the mouse
/// (DisplayInterface::MouseOn).
pub fn drawPosts(m: *MapState, view_proj: math.Mat4, all: bool) void {
    if (all) {
        for (m.placed.items) |*p| {
            const e = &m.world.entities.items[p.entity];
            if (!e.alive or !pickable(e) or !shownToPlayer(m, p.entity)) continue;
            drawPost(placedPosition(p), view_proj);
        }
    } else if (state.mouse_in) if (pickShip(m)) |i| drawPost(placedPosition(&m.placed.items[i]), view_proj);
}

pub fn drawPost(at: math.Vec3, view_proj: math.Mat4) void {
    if (@abs(at[1]) < 0.5) return;
    const matrix: math.Mat4 = .{ 1, 0, 0, 0, 0, at[1], 0, 0, 0, 0, 1, 0, at[0], 0, at[2], 1 };
    state.renderer.drawLines(if (at[1] > 0) &state.post_up else &state.post_down, math.mul(view_proj, matrix));
}

/// The unit's wireframe: five layers (`<odf>w1` .. `w5`) drawn on top of
/// each other, tinted when the hull is damaged.
pub fn wireframe(hd: *render.hud.Hud, u: *const render.ui.Ui, e: *const sim.Entity, t: *const sim.types.ObjectType, dst: render.ui.Rect) void {
    const frac = if (t.max_health > 0) e.health / t.max_health else 1;
    const tint: [4]f32 = if (frac > 0.5) .{ 1, 1, 1, 1 } else if (frac > 0.25) .{ 1, 0.9, 0.4, 1 } else .{ 1, 0.45, 0.4, 1 };
    var buf: [96]u8 = undefined;
    var low: [96]u8 = undefined;
    // A single picture "<name>_s" first (planets, moons), else the
    // wireframe frames "<name>w1".. (WireframeIcon::GetWireframe 0x4f7a60).
    if (std.fmt.bufPrint(&buf, "{s}_s", .{e.odf})) |single| {
        if (hd.drawSprite(u, std.ascii.lowerString(&low, single), dst, tint)) return;
    } else |_| {}
    var drawn = false;
    for (1..6) |k| {
        const name = std.fmt.bufPrint(&buf, "{s}w{d}", .{ e.odf, k }) catch return;
        if (hd.drawSprite(u, std.ascii.lowerString(&low, name), dst, tint)) drawn = true;
    }
    if (!drawn) {
        // No wireframe: the build button picture.
        const b = std.fmt.bufPrint(&buf, "b_{s}", .{e.odf}) catch return;
        _ = hd.drawSprite(u, std.ascii.lowerString(&low, b), dst, .{ 1, 1, 1, 1 });
    }
}
