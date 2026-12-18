//! The models placed on the map: building them for objects, sky and stars, team colours, finding an object's model and hardpoints.

const std = @import("std");
const Allocator = std.mem.Allocator;
const armada = @import("armada");
const render = @import("render");
const math = armada.math;
const sim = armada.sim;
const state = &@import("state.zig").state;
const MapState = @import("state.zig").MapState;
const ModelEntry = @import("state.zig").ModelEntry;
const Placed = @import("state.zig").Placed;
const explosionFor = @import("effects.zig").explosionFor;
const localParticles = @import("effects.zig").localParticles;
const localSprites = @import("effects.zig").localSprites;
const max_asteroids = @import("asteroids.zig").max_asteroids;
const toRender = @import("frame.zig").toRender;

/// Model for an ODF, built and uploaded on first use.
pub fn modelFor(odf_name: []const u8) ?*const ModelEntry {
    var buf: [128]u8 = undefined;
    if (odf_name.len > buf.len) return null;
    const key = std.ascii.lowerString(buf[0..odf_name.len], odf_name);
    if (state.models.get(key)) |m| return m;

    const entry = buildModel(key) catch null;
    const owned = state.gpa.dupe(u8, key) catch return entry;
    state.models.put(state.gpa, owned, entry) catch {};
    return entry;
}

pub fn buildModel(key: []const u8) !?*ModelEntry {
    var entry: ModelEntry = .{};
    var geometry_buf: [128]u8 = undefined;
    var geometry: []const u8 = key;
    var dont_load = false;
    // Planets: the game draws generated spheres instead of the SOD.
    const PlanetLook = struct { ground_distance: f32, ground: [32]u8 = undefined, ground_len: usize = 0, atmosphere: [32]u8 = undefined, atmosphere_len: usize = 0 };
    var planet_look: ?PlanetLook = null;
    if (state.odfs.resolve(state.gpa, key)) |obj_const| {
        var obj = obj_const;
        defer armada.odf.deinitObject(&obj, state.gpa);
        dont_load = obj.getBool("dont_load_SOD") orelse false;
        if (std.ascii.eqlIgnoreCase(obj.getString("classLabel") orelse "", "planet")) {
            // PlanetClass defaults: groundDistance 3, ground "PB_CLSSM",
            // atmosphere "PA_ECFR0".
            var look: PlanetLook = .{ .ground_distance = obj.getFloat("groundDistance") orelse 3 };
            // PlanetClass defaults: 0.07, 0.55, 1.
            entry.planet = .{
                .rotation_speed = obj.getFloat("rotationSpeed") orelse 0.07,
                .atmosphere_speed = obj.getFloat("relativeAtmosphereSpeed") orelse 0.55,
                .turbulence = (obj.getFloat("turbulence") orelse 1) > 0,
            };
            const g = obj.getString("groundTextureName") orelse "PB_CLSSM";
            const at = obj.getString("atmosphereTextureName") orelse "PA_ECFR0";
            look.ground_len = @min(g.len, look.ground.len);
            @memcpy(look.ground[0..look.ground_len], g[0..look.ground_len]);
            look.atmosphere_len = @min(at.len, look.atmosphere.len);
            @memcpy(look.atmosphere[0..look.atmosphere_len], at[0..look.atmosphere_len]);
            planet_look = look;
        }
        if (obj.getString("fireball")) |fb| {
            entry.fireball = explosionFor(fb);
            entry.self_destruct = explosionFor(obj.getString("selfDestruct") orelse "xselfbal");
        }
        entry.scale = obj.getFloat("scaleSOD") orelse 1;
        // BlackHole::InitializeGeometry (0x4a2d40): the model is scaled
        // by the class's ScaleSize (10 for the stock black hole).
        if (std.ascii.eqlIgnoreCase(obj.getString("classLabel") orelse "", "blackhole_obj")) {
            entry.scale *= obj.getFloat("ScaleSize") orelse 1;
        }
        if (obj.getString("baseName")) |base| {
            if (base.len <= geometry_buf.len) geometry = std.ascii.lowerString(geometry_buf[0..base.len], base);
        }
        if (std.ascii.eqlIgnoreCase(obj.getString("classLabel") orelse "", "asteroidfield")) {
            const lo = obj.getInt("minAsteroids") orelse 4;
            entry.asteroids = .{
                .min = @intCast(std.math.clamp(lo, 1, max_asteroids)),
                .max = @intCast(std.math.clamp(obj.getInt("maxAsteroids") orelse lo, lo, max_asteroids)),
                .radius = obj.getFloat("fieldRadius") orelse 100,
                .orbiting_speed = obj.getFloat("orbitingSpeed") orelse 1,
                .repel = obj.getFloat("repelIfWithin") orelse 0.7,
                .rotation_speed = obj.getFloat("rotationSpeed") orelse 0.2,
            };
        }
    } else |_| {}

    if (!dont_load) model: {
        const path = state.sod_files.get(geometry) orelse state.sod_files.get(key) orelse break :model;
        var arena_state = std.heap.ArenaAllocator.init(state.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const bytes = try state.sod_dir.readFileAlloc(state.io, path, arena, .limited(256 * 1024 * 1024));
        const file = try armada.sod.parse(arena, bytes);
        // Chains live in a per-model arena (the build arena is temporary).
        entry.arena = std.heap.ArenaAllocator.init(state.gpa);
        const keep = entry.arena.?.allocator();
        const m = try armada.model.build(keep, &file, .{ .lod = armada.model.mostDetailedLod(&file), .animate = true });
        entry.chains = m.chains;
        entry.chain_matrices = try keep.alloc(math.Mat4, m.chains.len);
        if (planet_look) |*look| {
            // The SOD gives only the size (its bounding radius). The game's
            // band size depends on distance; the finest (pi/64) is used.
            const p = try armada.model.planet(arena, m.radius(), look.ground_distance, look.ground[0..look.ground_len], look.atmosphere[0..look.atmosphere_len], std.math.pi / 64.0);
            entry.gpu = try state.renderer.upload(state.io, &state.textures, &state.sprite_lib, &p);
        } else {
            entry.gpu = try state.renderer.upload(state.io, &state.textures, &state.sprite_lib, &m);
            entry.vertices = m.vertices;
            entry.indices = m.indices;
            entry.bound_center = m.center();
            const half = math.scale(math.sub(m.bounds_max, m.bounds_min), 0.5);
            entry.bound_radius = @sqrt(math.dot(half, half));
            // The batches' names point into the SOD file (freed with the
            // build arena): keep copies of what chunks use.
            const kept = try keep.alloc(armada.model.Batch, m.batches.len);
            for (kept, m.batches) |*k, b| {
                k.* = b;
                k.node = try keep.dupe(u8, b.node);
                k.texture = "";
                k.uv_animation = "";
            }
            entry.batches = kept;
        }
        const nodes = try state.gpa.alloc(armada.model.SpriteNode, m.sprite_nodes.len);
        for (m.sprite_nodes, nodes) |sn, *n| n.* = .{ .name = try state.gpa.dupe(u8, sn.name), .position = sn.position, .damage = sn.damage, .group = sn.group };
        entry.sprite_nodes = nodes;
        const emitters = try state.gpa.alloc(armada.model.EmitterNode, m.emitters.len);
        for (m.emitters, emitters) |em, *n| n.* = .{ .name = try state.gpa.dupe(u8, em.name), .position = em.position, .direction = em.direction, .damage = em.damage, .group = em.group };
        entry.emitters = emitters;
        const hps = try state.gpa.alloc(armada.model.Hardpoint, m.hardpoints.len);
        for (m.hardpoints, hps) |hp, *o| o.* = .{ .name = try state.gpa.dupe(u8, hp.name), .position = hp.position, .forward = hp.forward };
        entry.hardpoints = hps;
    }
    if (entry.gpu == null and entry.asteroids == null) return null;
    const ptr = try state.gpa.create(ModelEntry);
    ptr.* = entry;
    return ptr;
}

/// The map's lighting as the game sets it up: the ambient colour from the
/// header (g_ambient) and its "dlight" objects, each a directional light
/// (ST3D_Directional_Light) shining along the object's front axis in the
/// colour of the object's first three values. Maps usually have two, one
/// shining down (white) and one up (a dim colour) that lights undersides;
/// a few have three, the most there are.
/// Without lights the viewer's default sun stays.
pub fn mapLight(bzn: *const armada.bzn.Bzn) render.Light {
    var light: render.Light = .{};
    if (bzn.ambient()) |a| light.ambient = a;
    var n: usize = 0;
    for (bzn.objects) |o| {
        if (!std.ascii.eqlIgnoreCase(o.odf, "dlight") or o.payload.len < 3) continue;
        var colour: [3]f32 = undefined;
        for (&colour, o.payload[0..3]) |*c, v| c.* = if (v.data.len == 4) @bitCast(std.mem.readInt(u32, v.data[0..4], .little)) else 0;
        // Row-major 3x4: the third row is the front axis, the direction
        // the light travels; the shader wants the way towards the light.
        const front = toRender(.{ o.transform[6], o.transform[7], o.transform[8] });
        const towards = math.normalize(.{ -front[0], -front[1], -front[2] });
        switch (n) {
            0 => {
                light.direction = towards;
                light.diffuse = colour;
            },
            1 => {
                light.direction2 = towards;
                light.diffuse2 = colour;
            },
            2 => {
                light.direction3 = towards;
                light.diffuse3 = colour;
            },
            else => break,
        }
        n += 1;
    }
    return light;
}

/// Background box. Names with their own SOD ("mbg02.sod") use it; plain
/// names ("mbgaqu") get the box the game builds in code: six faces
/// textured "<name>0".."<name>5" (armada.model.backgroundBox).
pub fn buildSky(arena: Allocator, name_raw: []const u8) !?render.GpuModel {
    var name = name_raw;
    if (std.ascii.endsWithIgnoreCase(name, ".sod")) name = name[0 .. name.len - 4];
    if (name.len == 0) return null;
    const key = try std.ascii.allocLowerString(arena, name);
    const m = if (state.sod_files.get(key)) |path| blk: {
        const bytes = try state.sod_dir.readFileAlloc(state.io, path, arena, .limited(64 * 1024 * 1024));
        const file = try armada.sod.parse(arena, bytes);
        break :blk try armada.model.build(arena, &file, .{ .lod = null });
    } else try armada.model.backgroundBox(arena, name);
    return try state.renderer.upload(state.io, &state.textures, &state.sprite_lib, &m);
}

/// Background stars from a starfield ODF ("ststars.odf"): keys like
/// `bstar.0 = 365` weight the sprite choice and `mstar.2.scale = .70`
/// scales that sprite. Counts, distances and sizes follow ART_CFG.h's
/// DETAIL_0 starfield settings.
pub fn buildStars(arena: Allocator, odf_name: []const u8, seed: u64) !render.GpuBillboards {
    var instances: std.ArrayList(render.BillboardInstance) = .empty;
    const Weighted = struct { name: []const u8, weight: u32, scale: f32 = 1 };
    var weights: [2]std.ArrayList(Weighted) = .{ .empty, .empty };
    var scales: std.StringHashMapUnmanaged(f32) = .empty;
    var name = odf_name;
    if (std.ascii.endsWithIgnoreCase(name, ".odf")) name = name[0 .. name.len - 4];
    if (state.odfs.resolve(state.gpa, name)) |obj_const| {
        var obj = obj_const;
        defer armada.odf.deinitObject(&obj, state.gpa);
        for (obj.entries) |e| {
            const value = if (e.tokens.len > 0) e.tokens[0].text else "0";
            if (std.ascii.endsWithIgnoreCase(e.key, ".scale")) {
                var sc = armada.odf.parseFloat(value) orelse 1;
                // Some files give a percentage ("bstar.7.scale = 100").
                if (sc > 10) sc /= 100;
                try scales.put(arena, try std.ascii.allocLowerString(arena, e.key[0 .. e.key.len - 6]), sc);
                continue;
            }
            const kind: usize = if (std.mem.startsWith(u8, e.key, "bstar.")) 0 else if (std.mem.startsWith(u8, e.key, "mstar.") or std.mem.startsWith(u8, e.key, "cstar.")) 1 else continue;
            const w = armada.odf.parseInt(value) orelse 0;
            if (w > 0) try weights[kind].append(arena, .{ .name = try arena.dupe(u8, e.key), .weight = @intCast(w) });
        }
        for (&weights) |*list| for (list.items) |*w| {
            const lower = try std.ascii.allocLowerString(arena, w.name);
            w.scale = scales.get(lower) orelse 1;
        };
    } else |_| {}

    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    const kinds = [_]struct { count: u32, dist: f32, dist_var: f32, size: f32, size_var: f32 }{
        .{ .count = 100, .dist = 20000, .dist_var = 10000, .size = 75, .size_var = 35 },
        .{ .count = 3, .dist = 20000, .dist_var = 6000, .size = 400, .size_var = 150 },
    };
    for (kinds, weights) |k, list| {
        var total: u32 = 0;
        for (list.items) |w| total += w.weight;
        if (total == 0) continue;
        for (0..k.count) |_| {
            var pick = rng.uintLessThan(u32, total);
            const chosen = for (list.items) |w| {
                if (pick < w.weight) break w;
                pick -= w.weight;
            } else list.items[0];
            const sprite = state.sprite_lib.sprite(chosen.name) orelse continue;
            // Uniform direction on the sphere.
            const z = rng.float(f32) * 2 - 1;
            const a = rng.float(f32) * std.math.tau;
            const r = @sqrt(1 - z * z);
            const d = k.dist - rng.float(f32) * k.dist_var;
            const size = (k.size - rng.float(f32) * k.size_var) * chosen.scale;
            try instances.append(arena, .{ .position = .{ r * @cos(a) * d, z * d, r * @sin(a) * d }, .size = .{ size, size }, .sprite = sprite });
        }
    }
    return state.renderer.makeBillboards(state.io, &state.textures, instances.items);
}

/// Team colour: team n uses player slot n (slot 0 is the neutral team):
/// its explicit colour, else its race's colour from teamcolor.odf
/// ("federation", "borg", ...), else a fixed order
/// (armada.teamcolors.default_team_order).
///
/// The game itself (Team::Load) takes each team's colour from the team
/// records at the end of the map (`indices`); game setup then recolours
/// the players of a skirmish (Program::GameOpenPostLoad). So missions use
/// the records (fed01: team 8, the intro's props, is "empty" grey).
pub fn teamColour(slots: []const armada.bzn.PlayerSlot, indices: ?[armada.bzn.team_count]i32, team: i32) [3]f32 {
    // A skirmish player's colour from the setup screen.
    if (state.skirmish) |sk| if (team >= 1 and team <= sk.players.len) {
        const c = sk.players[@intCast(team - 1)].colour;
        if (c > 0) if (armada.teamcolors.byIndex(state.team_colours, c)) |rgb| return rgb;
    };
    const setup_player = state.skirmish != null and team >= 1 and team < slots.len and slots[@intCast(team)].race.len > 0;
    if (!setup_player) if (indices) |idx| if (team >= 0 and team < idx.len)
        if (armada.teamcolors.byIndex(state.team_colours, idx[@intCast(team)])) |c| return c;
    if (team >= 1 and team < slots.len) {
        const slot = slots[@intCast(team)];
        if (slot.colour) |c| return c;
        // The level's colour for the team, by name (a2_fed02: the player
        // "federation", white; team 2 "gray").
        if (slot.colour_name.len > 0) if (armada.teamcolors.find(state.team_colours, slot.colour_name)) |c| return c;
        if (armada.teamcolors.find(state.team_colours, slot.race)) |c| return c;
    }
    const order = armada.teamcolors.default_team_order;
    const i: usize = @intCast(std.math.clamp(team, 0, order.len - 1));
    return armada.teamcolors.find(state.team_colours, order[i]) orelse .{ 0.5, 0.5, 0.5 };
}

/// The colour a model is tinted with, GameObject::GetTeamColor (0x4d5000):
/// in campaign missions (game type 2, set by SetupDefaultGame) the
/// colour of the object's race (ODF `race`, e.g. "federation" white),
/// whatever its team (capture swaps in the captor's race); otherwise,
/// and for objects without a race, its team's colour.
pub fn modelColour(m: *const MapState, e: *const sim.Entity) [3]f32 {
    if (state.skirmish == null) if (e.race().len > 0)
        if (armada.teamcolors.find(state.team_colours, e.race())) |c| return c;
    return m.team_rgb[@intCast(std.math.clamp(e.team, 0, sim.economy.max_teams - 1))];
}

/// World.hardpoint_at: a model hardpoint of an object, in Storm3D
/// coordinates (research pods on their station).
pub fn worldHardpoint(w: *const sim.World, id: u32, name: []const u8) ?[3]f32 {
    const m = &(state.map orelse return null);
    if (&m.world != w) return null;
    const pi = placedIndexOf(m, id) orelse return null;
    const p = &m.placed.items[pi];
    for (p.model.hardpoints) |hp| if (std.ascii.eqlIgnoreCase(hp.name, name)) {
        const r = math.transformPoint(p.matrix, hp.position);
        return .{ r[0], r[1], -r[2] };
    };
    return null;
}

/// A model hardpoint's forward axis in the world (sim coordinates).
pub fn worldHardpointDir(w: *const sim.World, id: u32, name: []const u8) ?[3]f32 {
    const m = &(state.map orelse return null);
    if (&m.world != w) return null;
    const pi = placedIndexOf(m, id) orelse return null;
    const p = &m.placed.items[pi];
    for (p.model.hardpoints) |hp| if (std.ascii.eqlIgnoreCase(hp.name, name)) {
        const f = hp.forward;
        const mx = p.matrix;
        var r: math.Vec3 = .{ mx[0] * f[0] + mx[4] * f[1] + mx[8] * f[2], mx[1] * f[0] + mx[5] * f[1] + mx[9] * f[2], mx[2] * f[0] + mx[6] * f[1] + mx[10] * f[2] };
        const len = @sqrt(math.dot(r, r));
        if (len < 1e-6) return null;
        r = math.scale(r, 1 / len);
        return .{ r[0], r[1], -r[2] };
    };
    return null;
}

pub fn placedIndexOf(m: *const MapState, id: u32) ?usize {
    for (m.placed.items, 0..) |p, i| if (p.entity + 1 == id) return i;
    return null;
}

pub fn placedOf(m: *const MapState, id: u32) ?*const Placed {
    if (id == 0) return null;
    for (m.placed.items) |*p| if (p.entity == id - 1) return p;
    return null;
}

/// The portrait panel (cinematicPanelArea): the portrait in
/// cinematicDisplayArea, else cinematicDefaultBackground, under the frame.
pub fn state_map() *const MapState {
    return &state.map.?;
}

pub fn placedMut(m: *MapState, entity: usize) ?*Placed {
    for (m.placed.items) |*p| if (p.entity == entity) return p;
    return null;
}

/// Adds models for entities that builders created since the last frame.
pub fn syncSpawned(m: *MapState) void {
    while (m.prev.items.len < m.world.entities.items.len) {
        const index = m.prev.items.len;
        const e = m.world.entities.items[index];
        m.prev.append(state.gpa, .{ .position = e.position, .heading = e.heading, .pitch = e.pitch }) catch return;
        const model = modelFor(e.odf) orelse continue;
        if (model.gpu == null) continue;
        var p: Placed = .{
            .model = model,
            .matrix = math.mul(math.translation(toRender(e.position)), math.scaling(model.scale)),
            .team = modelColour(m, &e),
            .entity = index,
            .mobile = e.movement.canMove(),
        };
        p.local_sprites = localSprites(model, false) catch null;
        p.local_particles = localParticles(model, "built", false) catch null;
        m.placed.append(state.gpa, p) catch p.deinitBuffers();
    }
}

/// Map-space position of `e`, interpolated between ticks like its model.
pub fn smoothPosition(e: *const sim.Entity) [3]f32 {
    const m = if (state.map) |*mm| mm else return e.position;
    const items = m.world.entities.items;
    const base = @intFromPtr(items.ptr);
    const at = @intFromPtr(e);
    if (at < base or at >= base + items.len * @sizeOf(sim.Entity)) return e.position;
    const index = (at - base) / @sizeOf(sim.Entity);
    if (index >= m.prev.items.len) return e.position;
    const prev = m.prev.items[index].position;
    var p: [3]f32 = undefined;
    for (0..3) |i| p[i] = prev[i] + (e.position[i] - prev[i]) * m.alpha;
    return p;
}

/// Render-space position of entity `index`, interpolated between ticks.
pub fn entityPosition(m: *const MapState, index: usize) math.Vec3 {
    const e = m.world.entities.items[index];
    const prev = m.prev.items[index].position;
    var p: [3]f32 = undefined;
    for (0..3) |i| p[i] = prev[i] + (e.position[i] - prev[i]) * m.alpha;
    return toRender(p);
}

pub fn modelRadius(p: *const Placed) f32 {
    return @max(p.model.gpu.?.radius * p.model.scale, 20);
}

pub fn placedPosition(p: *const Placed) math.Vec3 {
    return .{ p.matrix[12], p.matrix[13], p.matrix[14] };
}

/// A freighter's or cargo ship's load (DisplaySingleObject's flag
/// 0x80 / 0x80000000 branch): CargoAmtText (0x4f6ae0) at
/// infoSingleCaptainTextArea, "<cargo>: <amount>" (GUI_SD_CARGO_<kind>)
/// or GUI_SD_CARGO_EMPTY, in the cargo's colour; and the CargoBar at
/// infoSingleDilithiumBarArea, amount / capacity, tooltip
/// GUI_SD_BAR_FREIGHT_IS / GUI_SD_BAR_CARGO_IS, the rounded percentage,
/// GUI_SD_BAR_PERFULL (0x4f4940).
pub fn m_world_get(id: u32) ?*const sim.Entity {
    const m = if (state.map) |*mm| mm else return null;
    return m.world.getConst(id);
}
