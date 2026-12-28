//! Visual effects: explosions and debris, deaths, sparks, sprites and particles, warp flashes, shields, tractors, welds, construction bees, storms, special weapons, weapon fire, selection.

const std = @import("std");
const sokol = @import("sokol");
const sg = sokol.gfx;
const sapp = sokol.app;
const armada = @import("armada");
const render = @import("render");
const math = armada.math;
const sim = armada.sim;
const build_options = @import("build_options");
const state = &@import("state.zig").state;
const link = &@import("link.zig").link;
const Explosion = @import("state.zig").Explosion;
const MapState = @import("state.zig").MapState;
const ModelEntry = @import("state.zig").ModelEntry;
const Placed = @import("state.zig").Placed;
const entityPosition = @import("models.zig").entityPosition;
const modelColour = @import("models.zig").modelColour;
const modelFor = @import("models.zig").modelFor;
const modelRadius = @import("models.zig").modelRadius;
const placedIndexOf = @import("models.zig").placedIndexOf;
const placedMut = @import("models.zig").placedMut;
const placedOf = @import("models.zig").placedOf;
const placedPosition = @import("models.zig").placedPosition;
const shownToPlayer = @import("draw.zig").shownToPlayer;
const spatial = @import("sound.zig").spatial;
const stationFrame = @import("frame.zig").stationFrame;
const toRender = @import("frame.zig").toRender;

/// ART_CFG.h's ST3D_CHUNK_* (the compiled values as defaults).
pub const ChunkConfig = struct {
    max_chunks: usize = 3000,
    size_factor: f32 = 0.6,
    lifetime_avg: f32 = 3,
    lifetime_deviation: f32 = 1,
    max_angular_velocity: f32 = 4,
    max_velocity: f32 = 200,

    pub fn fromConfig(c: *const armada.cfg.Config) ChunkConfig {
        var r: ChunkConfig = .{};
        if (c.getFloat("ST3D_CHUNK_MANAGER_MAX_CHUNKS")) |v| r.max_chunks = @intFromFloat(@max(v, 0));
        if (c.getFloat("ST3D_CHUNK_SIZE_FACTOR")) |v| r.size_factor = @floatCast(v);
        if (c.getFloat("ST3D_CHUNK_LIFETIME_AVG")) |v| r.lifetime_avg = @floatCast(v);
        if (c.getFloat("ST3D_CHUNK_LIFETIME_DEVIATION")) |v| r.lifetime_deviation = @floatCast(v);
        if (c.getFloat("ST3D_CHUNK_MAX_ANGULAR_VELOCITY")) |v| r.max_angular_velocity = @floatCast(v);
        if (c.getFloat("ST3D_CHUNK_MAX_VELOCITY")) |v| r.max_velocity = @floatCast(v);
        return r;
    }
};

/// One ST3D_Instance::Fragment: an index buffer of the model's faces
/// grouped by chunk, drawn with the model's own vertex buffer.
pub const ChunkBurst = struct { ibuf: sg.Buffer, model: *const ModelEntry, live: u32 };

/// ST3D_Chunk: some faces of one mesh, flying and turning until their
/// lifetime runs out (ST3D_ChunkManager::SimulateAll 0x61acc0: no fading).
pub const Chunk = struct {
    burst: *ChunkBurst,
    /// The model's batches, with ranges in the burst's index buffer.
    batches: []render.renderer.GpuBatch,
    /// Rigid part (world, with the model's scale) and the offset that
    /// puts the chunk's centre at its origin.
    frame: math.Mat4,
    local: math.Mat4,
    velocity: math.Vec3,
    spin: math.Vec3,
    life: f32,
    team: [3]f32,
};

/// ST3D_Instance::Fragment (0x62eb20) with no initial velocity:
/// ST3D_ChunkManager::FragmentRecursive (0x61ae20) runs CreateChunks
/// (0x61b7c0) on every mesh of the model. The chunk size is
/// ST3D_CHUNK_SIZE_FACTOR × the mesh's radius. Until no face is left,
/// SelectFaces (0x61b5b0) takes a random face and every face with a
/// corner closer than the chunk size to its first corner. A chunk
/// (ST3D_Chunk 0x61bcd0) is centred on its vertices; it lives
/// LIFETIME_AVG ± LIFETIME_DEVIATION s, flies in a random direction at up
/// to MAX_VELOCITY (× √(r/100) for a mesh radius r over 100) and spins
/// at up to MAX_ANGULAR_VELOCITY per axis (× 100/size for chunks over
/// 100). Past MAX_CHUNKS the oldest go.
pub fn fragment(model: *const ModelEntry, world: math.Mat4, team: [3]f32, base: math.Vec3) void {
    const gpu = &(model.gpu orelse return);
    if (model.indices.len == 0 or model.batches.len != gpu.batches.len) return;
    const cfg = state.chunk_cfg;
    const gpa = state.gpa;
    const V = @Vector(3, f32);
    const r = state.chunk_rng.random();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var order: std.ArrayList(u32) = .empty;
    const Face = struct { batch: u16, first: u32 };
    const Planned = struct { faces: []const Face, centre: math.Vec3, size: f32, mesh_radius: f32, chain: ?u16 };
    var planned: std.ArrayList(Planned) = .empty;
    // Each mesh node in turn.
    for (model.batches, 0..) |b0, bi0| {
        var seen = false;
        for (model.batches[0..bi0]) |bp| if (std.mem.eql(u8, bp.node, b0.node)) {
            seen = true;
            break;
        };
        if (seen) continue;
        var faces: std.ArrayList(Face) = .empty;
        var lo: V = @splat(std.math.inf(f32));
        var hi: V = @splat(-std.math.inf(f32));
        for (model.batches, 0..) |b, bi| {
            if (!std.mem.eql(u8, b.node, b0.node) or b.blend == .additive) continue;
            var f = b.first_index;
            while (f + 2 < b.first_index + b.index_count) : (f += 3) {
                faces.append(arena, .{ .batch = @intCast(bi), .first = f }) catch return;
                for (0..3) |k| {
                    const v: V = model.vertices[model.indices[f + k]].position;
                    lo = @min(lo, v);
                    hi = @max(hi, v);
                }
            }
        }
        if (faces.items.len == 0) continue;
        const mid = (lo + hi) * @as(V, @splat(0.5));
        const mesh_radius = @sqrt(@reduce(.Add, (hi - mid) * (hi - mid)));
        const size = cfg.size_factor * mesh_radius;
        const size2 = size * size;
        var rest = faces.items;
        while (rest.len > 0) {
            // SelectFaces: a random seed, then the faces near its corner.
            var chosen: std.ArrayList(Face) = .empty;
            const si = r.uintLessThan(usize, rest.len);
            const seed = rest[si];
            rest[si] = rest[rest.len - 1];
            rest.len -= 1;
            chosen.append(arena, seed) catch return;
            const anchor: V = model.vertices[model.indices[seed.first]].position;
            var i: usize = 0;
            while (i < rest.len) {
                var near = false;
                for (0..3) |k| {
                    const d = @as(V, model.vertices[model.indices[rest[i].first + k]].position) - anchor;
                    if (@reduce(.Add, d * d) < size2) near = true;
                }
                if (near) {
                    chosen.append(arena, rest[i]) catch return;
                    rest[i] = rest[rest.len - 1];
                    rest.len -= 1;
                } else i += 1;
            }
            // The chunk's centre: the mean of its vertices.
            var ids: std.ArrayList(u32) = .empty;
            for (chosen.items) |fc| for (0..3) |k| ids.append(arena, model.indices[fc.first + k]) catch return;
            std.mem.sort(u32, ids.items, {}, std.sort.asc(u32));
            var sum: V = @splat(0);
            var n: f32 = 0;
            var last: ?u32 = null;
            for (ids.items) |id| if (last != id) {
                last = id;
                sum += @as(V, model.vertices[id].position);
                n += 1;
            };
            const centre: V = sum / @as(V, @splat(n));
            var reach: f32 = 0;
            for (ids.items) |id| {
                const d = @as(V, model.vertices[id].position) - centre;
                reach = @max(reach, @reduce(.Add, d * d));
            }
            planned.append(arena, .{ .faces = chosen.items, .centre = centre, .size = @sqrt(reach), .mesh_radius = mesh_radius, .chain = model.batches[seed.batch].chain }) catch return;
        }
    }
    if (planned.items.len == 0) return;
    // One index buffer: each chunk's faces, batch by batch.
    var ranges: std.ArrayList([]render.renderer.GpuBatch) = .empty;
    for (planned.items) |pl| {
        var list: std.ArrayList(render.renderer.GpuBatch) = .empty;
        for (gpu.batches, 0..) |gb, bi| {
            const first: u32 = @intCast(order.items.len);
            for (pl.faces) |fc| if (fc.batch == bi) {
                order.appendSlice(arena, model.indices[fc.first .. fc.first + 3]) catch return;
            };
            const count: u32 = @as(u32, @intCast(order.items.len)) - first;
            if (count == 0) continue;
            var copy = gb;
            copy.first = first;
            copy.count = count;
            copy.chain = null;
            copy.uv_animation = null;
            list.append(gpa, copy) catch return;
        }
        ranges.append(arena, list.toOwnedSlice(gpa) catch return) catch return;
    }
    const burst = gpa.create(ChunkBurst) catch return;
    burst.* = .{ .ibuf = sg.makeBuffer(.{ .usage = .{ .index_buffer = true }, .data = sg.asRange(order.items), .label = "chunks" }), .model = model, .live = 0 };
    for (planned.items, ranges.items) |pl, batches| {
        // Past the limit the oldest chunk goes.
        if (cfg.max_chunks > 0 and state.chunks.items.len >= cfg.max_chunks) dropChunk(0);
        const chain_m = if (pl.chain) |c| (if (c < model.chain_matrices.len) model.chain_matrices[c] else math.identity) else math.identity;
        const centre4 = math.transformPoint(chain_m, pl.centre);
        const back: math.Vec3 = .{ -centre4[0], -centre4[1], -centre4[2] };
        // A random direction on the sphere, a random speed.
        const y = r.float(f32) * 2 - 1;
        const ring = @sqrt(1 - y * y);
        const a = (r.float(f32) * 2 - 1) * std.math.pi;
        var max_v = cfg.max_velocity;
        if (pl.mesh_radius > 100) max_v *= @sqrt(pl.mesh_radius * 0.01);
        const speed = r.float(f32) * max_v;
        var max_w = cfg.max_angular_velocity;
        if (pl.size > 100) max_w *= 100 / pl.size;
        state.chunks.append(gpa, .{
            .burst = burst,
            .batches = batches,
            .frame = math.mul(world, math.translation(centre4)),
            .local = math.mul(math.translation(back), chain_m),
            .velocity = .{ base[0] + @sin(a) * ring * speed, base[1] + y * speed, base[2] + @cos(a) * ring * speed },
            .spin = .{ (r.float(f32) * 2 - 1) * max_w, (r.float(f32) * 2 - 1) * max_w, (r.float(f32) * 2 - 1) * max_w },
            .life = cfg.lifetime_avg + (r.float(f32) * 2 - 1) * cfg.lifetime_deviation,
            .team = team,
        }) catch {
            gpa.free(batches);
            continue;
        };
        burst.live += 1;
    }
    if (burst.live == 0) {
        sg.destroyBuffer(burst.ibuf);
        gpa.destroy(burst);
    }
}

pub fn dropChunk(i: usize) void {
    const c = state.chunks.orderedRemove(i);
    state.gpa.free(c.batches);
    c.burst.live -= 1;
    if (c.burst.live == 0) {
        sg.destroyBuffer(c.burst.ibuf);
        state.gpa.destroy(c.burst);
    }
}

/// SimulateAll: turn (Spinner), move, and go when the lifetime is out.
pub fn updateChunks(dt: f32) void {
    var i: usize = 0;
    while (i < state.chunks.items.len) {
        const c = &state.chunks.items[i];
        c.life -= dt;
        if (c.life <= 0) {
            dropChunk(i);
            continue;
        }
        const pos: math.Vec3 = .{ c.frame[12], c.frame[13], c.frame[14] };
        var rest = c.frame;
        rest[12] = 0;
        rest[13] = 0;
        rest[14] = 0;
        const turn = math.mul(math.rotationZ(c.spin[2] * dt), math.mul(math.rotationY(c.spin[1] * dt), math.rotationX(c.spin[0] * dt)));
        c.frame = math.mul(math.translation(.{ pos[0] + c.velocity[0] * dt, pos[1] + c.velocity[1] * dt, pos[2] + c.velocity[2] * dt }), math.mul(rest, turn));
        i += 1;
    }
}

pub fn drawChunks(m: *const MapState, view_proj: math.Mat4, phase: render.renderer.Phase) void {
    for (state.chunks.items) |*c| {
        const mg = &(c.burst.model.gpu orelse continue);
        const gpu: render.GpuModel = .{ .vbuf = mg.vbuf, .ibuf = c.burst.ibuf, .batches = c.batches, .radius = mg.radius, .center = mg.center };
        var light = m.light;
        light.team = c.team;
        light.time = state.anim_time;
        state.renderer.drawModel(&gpu, view_proj, math.mul(c.frame, c.local), &.{}, light, phase);
    }
}

pub fn clearChunks() void {
    state.deaths.clearAndFree(state.gpa);
    state.warp_flashes.clearAndFree(state.gpa);
    state.sparks.clearAndFree(state.gpa);
    state.explode_sounds.clearAndFree(state.gpa);
    while (state.chunks.items.len > 0) dropChunk(state.chunks.items.len - 1);
    state.chunks.deinit(state.gpa);
    state.chunks = .empty;
    state.cocoon_last.deinit(state.gpa);
    state.cocoon_last = .empty;
}

/// Craft death (Craft::InitialExplode 0x4c68e0, DramaticDeathSequence
/// 0x4c69e0, Explode 0x4c6ab0) and the hit sparks: the executable's
/// constants.
pub const death_cfg = struct {
    const drifting_threshold: f32 = 1;
    const stationary: f32 = 3;
    const drifting: f32 = 5;
    const hero: f32 = 5;
    /// TIME_BETWEEN_EXPLOSION_SPARKS.
    const spark_period: f32 = 0.05;
    /// SYSTEM_EXPLOSION_SIZE_FACTOR x bounding radius, at least
    /// SYSTEM_EXPLOSION_MINIMUM_SIZE.
    const spark_size_factor: f32 = 0.14;
    const spark_min_size: f32 = 4;
    /// NodeParticleEffect: a particle lives a second; at most 4 on an
    /// object and 200 in all at a time.
    const spark_life: f32 = 1;
    const sparks_per_object: usize = 4;
    const sparks_max: usize = 200;
    /// EXPLODE_CHUNK_FACTOR and SELF_DESTRUCT_CHUNK_FACTOR: the craft's
    /// velocity given to its chunks.
    const chunk_factor: f32 = 1;
    const self_destruct_chunk_factor: f32 = 2.5;
};

pub const Death = struct {
    entity: usize,
    age: f32 = 0,
    duration: f32,
    /// Drift (render space, per second).
    velocity: math.Vec3,
    spark_clock: f32 = 0,
    /// state.time when it blew up; null while dying.
    exploded: ?f32 = null,
    self_destruct: bool = false,
    /// Seen by the player when it died.
    shown: bool = true,
};

/// A sprite stuck to an object (model space), SYSTEM_EXPLOSION_SPRITE_
/// ARRAY's systemexpl1..7.
pub const Spark = struct {
    entity: usize,
    local: math.Vec3,
    age: f32 = 0,
    size: f32,
    sprite: u8,
};

pub fn deathOf(entity: usize) ?*const Death {
    for (state.deaths.items) |*d| if (d.entity == entity) return d;
    return null;
}

/// NodeParticleEffect::AddParticle (0x4734c0): one more spark on the
/// object unless it already has four (or 200 are alive).
pub fn addSpark(p: *const Placed, local: math.Vec3) void {
    if (state.sparks.items.len >= death_cfg.sparks_max) return;
    var n: usize = 0;
    for (state.sparks.items) |s| if (s.entity == p.entity) {
        n += 1;
    };
    if (n >= death_cfg.sparks_per_object) return;
    const r = state.spark_rng.random();
    const radius = (if (p.model.gpu) |g| g.radius else 1) * p.model.scale;
    state.sparks.append(state.gpa, .{
        .entity = p.entity,
        .local = local,
        .size = @max(radius * death_cfg.spark_size_factor, death_cfg.spark_min_size),
        .sprite = r.uintLessThan(u8, 7) + 1,
    }) catch {};
}

/// ST3D_Instance::GetRandomVertex.
pub fn randomVertex(model: *const ModelEntry) math.Vec3 {
    if (model.vertices.len == 0) return model.bound_center;
    return model.vertices[state.spark_rng.random().uintLessThan(usize, model.vertices.len)].position;
}

/// Where a hit lands on the model: of a handful of its vertices, the one
/// furthest toward `dir` (model space).
pub fn hitVertex(model: *const ModelEntry, dir: math.Vec3) math.Vec3 {
    if (model.vertices.len == 0) return model.bound_center;
    const r = state.spark_rng.random();
    var best = model.vertices[0].position;
    var best_d = -std.math.inf(f32);
    for (0..24) |_| {
        const v = model.vertices[r.uintLessThan(usize, model.vertices.len)].position;
        const d = math.dot(v, dir);
        if (d > best_d) {
            best_d = d;
            best = v;
        }
    }
    return best;
}

/// Craft::DamageAlloc: a hit that gets past the shields sets off a
/// system explosion sprite where it lands.
pub fn collectHitSparks(m: *MapState) void {
    for (m.world.hits.items) |h| {
        if (!h.hull) continue;
        const idx = h.target - 1;
        if (!shownToPlayer(m, idx)) continue;
        const p = placedOf(m, h.target) orelse continue;
        const e = &m.world.entities.items[idx];
        var dir: math.Vec3 = .{ 0, 0, 1 };
        if (h.from) |f| {
            const d = toRender(.{ f[0] - e.position[0], f[1] - e.position[1], f[2] - e.position[2] });
            if (math.dot(d, d) > 1e-6) {
                const ax = axes(p);
                dir = math.normalize(.{ math.dot(d, ax[0]), math.dot(d, ax[1]), math.dot(d, ax[2]) });
            }
        }
        addSpark(p, hitVertex(p.model, dir));
    }
}

/// The death sequences: dying crafts drift and spark until their time
/// is up, then explode (fireball, chunks, sound).
pub fn updateDeaths(m: *MapState, dt: f32) void {
    var i: usize = 0;
    while (i < state.deaths.items.len) {
        const d = &state.deaths.items[i];
        const p = placedMut(m, d.entity) orelse {
            _ = state.deaths.swapRemove(i);
            continue;
        };
        if (d.exploded) |at| {
            const ex = if (d.self_destruct and p.model.self_destruct != null) p.model.self_destruct else p.model.fireball;
            const length = if (ex) |x| x.length else 0;
            if (state.time - at > length) {
                _ = state.deaths.swapRemove(i);
                continue;
            }
            i += 1;
            continue;
        }
        d.age += dt;
        p.matrix[12] += d.velocity[0] * dt;
        p.matrix[13] += d.velocity[1] * dt;
        p.matrix[14] += d.velocity[2] * dt;
        d.spark_clock += dt;
        while (d.spark_clock >= death_cfg.spark_period) {
            d.spark_clock -= death_cfg.spark_period;
            if (d.shown) addSpark(p, randomVertex(p.model));
        }
        if (d.age >= d.duration) {
            d.exploded = state.time;
            if (d.shown) {
                const factor = if (d.self_destruct) death_cfg.self_destruct_chunk_factor else death_cfg.chunk_factor;
                fragment(p.model, p.matrix, p.team, math.scale(d.velocity, factor));
                const ex = if (d.self_destruct and p.model.self_destruct != null) p.model.self_destruct else p.model.fireball;
                if (ex) |x| state.explode_sounds.append(state.gpa, .{ .sound = x.sound, .at = placedPosition(p) }) catch {};
            }
            // Its sparks go with it.
            var k: usize = 0;
            while (k < state.sparks.items.len) {
                if (state.sparks.items[k].entity == d.entity) _ = state.sparks.swapRemove(k) else k += 1;
            }
        }
        i += 1;
    }
    var j: usize = 0;
    while (j < state.sparks.items.len) {
        state.sparks.items[j].age += dt;
        if (state.sparks.items[j].age >= death_cfg.spark_life) _ = state.sparks.swapRemove(j) else j += 1;
    }
}

/// NodeParticleEffect::Render: each spark's flipbook, `size` each way.
pub fn drawSparks(m: *const MapState, view_proj: math.Mat4) void {
    const eye = state.camera.eye();
    for (state.sparks.items) |s| {
        const p = placedOf(m, @intCast(s.entity + 1)) orelse continue;
        var nb: [16]u8 = undefined;
        const name = std.fmt.bufPrint(&nb, "systemexpl{d}", .{s.sprite}) catch continue;
        const st = spriteFrame(name, s.age, 0) orelse continue;
        const c = math.transformPoint(p.matrix, s.local);
        const to_eye = math.normalize(math.sub(eye, c));
        const right = math.scale(math.normalize(math.cross(.{ 0, 1, 0 }, to_eye)), s.size);
        const up = math.scale(math.normalize(math.cross(to_eye, right)), s.size);
        state.renderer.drawQuad(view_proj, .{
            math.sub(math.sub(c, right), up),
            math.sub(math.add(c, right), up),
            math.add(math.add(c, right), up),
            math.add(math.sub(c, right), up),
        }, st.tex, st.uv, .{ 1, 1, 1, 1 });
    }
}

/// After each step: crafts destroyed in sight break up (Craft::Explode
/// 0x4c6ab0 fragments the model); a cocoon bursts where it was last
/// drawn when its embryo is done or gives up (Evolver::
/// mRemoveConstructionEffect / mCancelConstructionEffect).
pub fn collectChunks(m: *MapState) void {
    while (state.chunked_destroyed < m.world.destroyed.items.len) : (state.chunked_destroyed += 1) {
        const id = m.world.destroyed.items[state.chunked_destroyed];
        const e = m.world.getConst(id) orelse continue;
        if (e.recycled) continue;
        const t = e.object_type orelse continue;
        if (t.kind != .ship and !sim.types.isStation(t.kind)) continue;
        for (m.placed.items) |*p| if (p.entity == id - 1) {
            // Craft::InitialExplode (0x4c68e0): moving faster than
            // DRIFTING_THRESHOLD it drifts for DRIFTING_DEATH_SEQUENCE_
            // DURATION, a hero lasts HERO_..., others STATIONARY_....
            const prev = m.prev.items[p.entity].position;
            const vel = math.scale(math.sub(toRender(e.position), toRender(prev)), 1 / sim.dt);
            const speed = @sqrt(math.dot(vel, vel));
            const drifting = speed > death_cfg.drifting_threshold;
            const duration = if (drifting) death_cfg.drifting else if (t.hero) death_cfg.hero else death_cfg.stationary;
            state.deaths.append(state.gpa, .{
                .entity = p.entity,
                .duration = duration,
                .velocity = if (drifting) vel else .{ 0, 0, 0 },
                .self_destruct = e.destruct_radius > 0,
                .shown = shownToPlayer(m, p.entity),
            }) catch {};
            break;
        };
    }
    for (m.world.building.items) |b| {
        if (b.kind != .produced and b.kind != .embryo_cancel) continue;
        const kv = state.cocoon_last.fetchRemove(b.builder) orelse continue;
        const model = modelFor("8472_cocoon") orelse continue;
        for (m.placed.items) |*p| if (p.entity == b.builder - 1) {
            if (shownToPlayer(m, p.entity)) fragment(model, kv.value, p.team, .{ 0, 0, 0 });
            break;
        };
    }
}

pub const Cocoon = struct { t: f32, item: *const sim.ObjectType, embryo: *const sim.ObjectType };

/// The embryo's growth (Evolver +0x2b0: built time / build time) while
/// it builds, or null.
pub fn cocoonOf(e: *const sim.Entity) ?Cocoon {
    const et = e.object_type orelse return null;
    if (!et.evolver or !e.build_paid) return null;
    const item = e.queue[0] orelse return null;
    return .{ .t = std.math.clamp(e.build_progress / @max(item.build_time, 0.1), 0, 1), .item = item, .embryo = et };
}

/// Evolver::mUpdateConstructionEffect (0x4b0a10): 8472_cocoon.sod around
/// the embryo, fitted to a box. In the first third (a = 3t) the box is
/// the embryo's model box × (1 + 0.8a) and the cocoon fades in (its
/// CocoonInstance +0x98, which ComputeFadeOut multiplies in). After it
/// (u = (t - 1/3) × 1.5, k = sin²(u π/2)) the box grows from the embryo's
/// to the item's model box by k, × 1.8. The cocoon is scaled per axis to
/// the box (SetScaleEffect type 2) and centred on it.
pub fn drawCocoon(p: *const Placed, e: *const sim.Entity, c: Cocoon, view_proj: math.Mat4, light_in: render.renderer.Light, phase: render.renderer.Phase) void {
    const model = modelFor("8472_cocoon") orelse return;
    const gpu = &(model.gpu orelse return);
    const cs = state.sizes.size("8472_cocoon");
    const es = state.sizes.size(c.embryo.model_name);
    var lo = es.min;
    var hi = es.max;
    var s: f32 = undefined;
    var light = light_in;
    if (c.t < 1.0 / 3.0) {
        const a = c.t * 3;
        s = 1 + 0.8 * a;
        light.opacity = @max(a, 0.01);
    } else {
        const u = (c.t - 1.0 / 3.0) * 1.5;
        const k = std.math.pow(f32, @sin(u * std.math.pi * 0.5), 2);
        const is = state.sizes.size(c.item.model_name);
        for (0..3) |i| {
            lo[i] += (is.min[i] - lo[i]) * k;
            hi[i] += (is.max[i] - hi[i]) * k;
        }
        s = 1.8;
    }
    var scale: [3]f32 = undefined;
    var shift: [3]f32 = undefined;
    for (0..3) |i| {
        const cw = cs.max[i] - cs.min[i];
        scale[i] = if (cw > 0) (hi[i] - lo[i]) / cw * s else s;
        shift[i] = (lo[i] + hi[i]) * 0.5 - (cs.min[i] + cs.max[i]) * 0.5 * scale[i];
    }
    const local: math.Mat4 = .{ scale[0], 0, 0, 0, 0, scale[1], 0, 0, 0, 0, scale[2], 0, shift[0], shift[1], shift[2], 1 };
    const world = math.mul(p.matrix, local);
    state.cocoon_last.put(state.gpa, e.id, world) catch {};
    state.renderer.drawModel(gpu, view_proj, world, model.chain_matrices, light, phase);
}

pub const damage_groups = std.enums.values(armada.model.DamageGroup).len;

/// Whether a damage group's effects show: the model's general damage
/// effects below half hull (a guess); a system's (Damage/Engines, Life,
/// Target, Shield, Sensors) while that system is below full strength;
/// crew effects below half the crew. Borg ones are not used yet.
pub fn damaged(e: *const sim.Entity, group: usize) bool {
    const t = e.object_type orelse return false;
    const g: armada.model.DamageGroup = @fromBackingInt(@intCast(group));
    return switch (g) {
        .general => t.max_health > 0 and e.health < t.max_health * 0.5,
        .engines, .life_support, .weapons, .shield_generator, .sensors => blk: {
            const k = group - 1;
            break :blk t.subsystems[k] > 0 and e.systems[k] < t.subsystems[k];
        },
        .crew => t.costs.crew > 0 and e.crew < t.costs.crew * 0.5,
        .borg => false,
    };
}

/// Builds damage effects for groups that just started to show.
pub fn updateDamageEffects(m: *MapState) void {
    for (m.placed.items) |*p| {
        const e = &m.world.entities.items[p.entity];
        for (0..damage_groups) |g| {
            const bit = @as(u8, 1) << @intCast(g);
            if (p.damage_built & bit != 0 or !damaged(e, g)) continue;
            p.damage_built |= bit;
            const group: armada.model.DamageGroup = @fromBackingInt(@intCast(g));
            p.damage_sprites[g] = localSpritesGroup(p.model, group) catch null;
            p.damage_particles[g] = localParticlesGroup(p.model, group) catch null;
        }
    }
}

pub fn drawExplosion(m: *const MapState, p: *const Placed, e: *const sim.Entity, view_proj: math.Mat4, view: math.Mat4, phase: render.renderer.Phase) void {
    var ex = p.model.fireball orelse return;
    var age = (@as(f32, @floatFromInt(m.world.tick - e.destroyed_tick)) + m.alpha) * sim.dt;
    if (deathOf(p.entity)) |d| {
        const at = d.exploded orelse return;
        if (!d.shown) return;
        age = state.time - at;
        if (d.self_destruct) if (p.model.self_destruct) |sd| {
            ex = sd;
        };
    }
    if (age > ex.length) return;
    // FireballExplosion::Init / Submit (0x465470, 0x4656d0): the fireball
    // model at its own size where the object was (each class names its
    // own explosion, sized for it); the object's radius only becomes the
    // explosion's bounding sphere (Explosion::Init 0x464850).
    const size = modelRadius(p);
    const at = math.translation(placedPosition(p));
    // Turned slowly about an axis of its own (Init: a random unit axis,
    // 0.01 rad a frame; ours at 30 frames a second).
    var h = std.hash.Wyhash.hash(p.entity, "fireball");
    var axis: math.Vec3 = undefined;
    for (&axis) |*c| {
        c.* = @as(f32, @floatFromInt(h & 0xffff)) / 32768.0 - 1;
        h >>= 16;
    }
    if (math.dot(axis, axis) < 1e-4) axis = .{ 0, 1, 0 };
    const model = math.mul(at, axisRotation(math.normalize(axis), age * 0.3));
    if (state.show_sprites) state.renderer.drawBillboards(&ex.sprites, math.mul(view_proj, model), math.mul(view, model), phase, age);
    // FireballExplosion::Simulate (0x465510): the shockwave after
    // shockwaveDelay, only for objects larger than shockwaveMinimum. It
    // grows at `rate` up to the object's radius x `radiusFactor`, in its
    // `color`, fading as it grows (`fadeFactor` not worked out).
    if (phase == .additive and ex.shockwave_rate > 0 and age > ex.shockwave_delay and size > ex.shockwave_minimum) {
        const max_r = if (ex.shockwave_radius_factor > 0) size * ex.shockwave_radius_factor else std.math.inf(f32);
        const r = (age - ex.shockwave_delay) * ex.shockwave_rate;
        if (r > 0 and r < max_r) drawShockBand(placedPosition(p), r, ex.shockwave_colour, if (std.math.isInf(max_r)) 0.8 else 0.8 * (1 - r / max_r), view_proj);
    }
}

/// Rotation by `angle` about the unit `axis` (Rodrigues).
pub fn axisRotation(axis: math.Vec3, angle: f32) math.Mat4 {
    const c = @cos(angle);
    const s = @sin(angle);
    const t = 1 - c;
    const x = axis[0];
    const y = axis[1];
    const z = axis[2];
    return .{
        t * x * x + c,     t * x * y + s * z, t * x * z - s * y, 0,
        t * x * y - s * z, t * y * y + c,     t * y * z + s * x, 0,
        t * x * z + s * y, t * y * z - s * x, t * z * z + c,     0,
        0,                 0,                 0,                 1,
    };
}

/// A shockwave: a flat band in the horizontal plane at `centre`, from 0.9
/// of `r` out to `r`.
pub fn drawShockBand(centre: math.Vec3, r: f32, colour: [3]f32, alpha: f32, view_proj: math.Mat4) void {
    if (alpha <= 0) return;
    const segments = 48;
    const white = state.renderer.white;
    for (0..segments) |k| {
        const a0 = @as(f32, @floatFromInt(k)) / segments * 2 * std.math.pi;
        const a1 = @as(f32, @floatFromInt(k + 1)) / segments * 2 * std.math.pi;
        const o0: math.Vec3 = .{ centre[0] + @cos(a0) * r, centre[1], centre[2] + @sin(a0) * r };
        const o1: math.Vec3 = .{ centre[0] + @cos(a1) * r, centre[1], centre[2] + @sin(a1) * r };
        const r_in = r * 0.9;
        const n0: math.Vec3 = .{ centre[0] + @cos(a0) * r_in, centre[1], centre[2] + @sin(a0) * r_in };
        const n1: math.Vec3 = .{ centre[0] + @cos(a1) * r_in, centre[1], centre[2] + @sin(a1) * r_in };
        state.renderer.drawQuad(view_proj, .{ o0, o1, n1, n0 }, white, .{ 0, 0, 1, 1 }, .{ colour[0], colour[1], colour[2], alpha });
    }
}

/// Explosion for a fireball ODF, built on first use.
pub fn explosionFor(odf_name: []const u8) ?*const Explosion {
    var buf: [128]u8 = undefined;
    if (odf_name.len > buf.len) return null;
    const key = std.ascii.lowerString(buf[0..odf_name.len], odf_name);
    if (state.explosions.get(key)) |e| return e;
    const built = buildExplosion(key) catch null;
    const owned = state.gpa.dupe(u8, key) catch return built;
    state.explosions.put(state.gpa, owned, built) catch {};
    return built;
}

pub fn buildExplosion(key: []const u8) !?*Explosion {
    var obj = state.odfs.resolve(state.gpa, key) catch return null;
    defer armada.odf.deinitObject(&obj, state.gpa);
    const db = obj.getString("dbName") orelse return null;
    var name_buf: [128]u8 = undefined;
    if (db.len > name_buf.len) return null;
    const path = state.sod_files.get(std.ascii.lowerString(name_buf[0..db.len], db)) orelse return null;
    var arena_state = std.heap.ArenaAllocator.init(state.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = try armada.sod.parse(arena, try state.sod_dir.readFileAlloc(state.io, path, arena, .limited(64 * 1024 * 1024)));
    const model = try armada.model.build(arena, &file, .{ .include_damage = true });
    var radius: f32 = 1;
    for (model.sprite_nodes) |sn| radius = @max(radius, @sqrt(math.dot(sn.position, sn.position)));
    var ex: Explosion = .{
        .sprites = try spriteBillboards(model.sprite_nodes, 1, false),
        .radius = radius,
        .length = obj.getFloat("length") orelse 2,
        .shockwave_delay = obj.getFloat("shockwaveDelay") orelse 0,
        .shockwave_minimum = obj.getFloat("shockwaveMinimum") orelse 0,
        .sound = if (obj.getString("explSound")) |snd| try state.gpa.dupe(u8, snd) else "",
    };
    if (obj.getString("shockwave")) |sw| {
        if (state.odfs.resolve(state.gpa, sw)) |sw_const| {
            var shock = sw_const;
            defer armada.odf.deinitObject(&shock, state.gpa);
            ex.shockwave_rate = shock.getFloat("rate") orelse 0;
            ex.shockwave_radius_factor = shock.getFloat("radiusFactor") orelse 0;
            const cl = shock.getList("color");
            if (cl.len >= 3) for (0..3) |i| {
                ex.shockwave_colour[i] = std.math.clamp((std.fmt.parseFloat(f32, cl[i].text) catch 255) / 255, 0, 1);
            };
        } else |_| {}
    }
    const ptr = try state.gpa.create(Explosion);
    ptr.* = ex;
    return ptr;
}

/// Sprite nodes in model space. Drawn with the model matrix M = R*s, whose
/// camera axes (rows of view*M) have length s, so sizes are divided by s
/// once to end up scaled by s like the static ones.
pub fn localSprites(m: *const ModelEntry, damage: bool) !render.GpuBillboards {
    return spriteBillboards(m.sprite_nodes, m.scale, damage);
}

pub fn localSpritesGroup(m: *const ModelEntry, group: armada.model.DamageGroup) !render.GpuBillboards {
    return spriteBillboardsFiltered(m.sprite_nodes, m.scale, true, group);
}

pub fn spriteBillboards(nodes: []const armada.model.SpriteNode, scale: f32, damage: bool) !render.GpuBillboards {
    return spriteBillboardsFiltered(nodes, scale, damage, null);
}

pub fn spriteBillboardsFiltered(nodes: []const armada.model.SpriteNode, scale: f32, damage: bool, group: ?armada.model.DamageGroup) !render.GpuBillboards {
    const m: struct { scale: f32 } = .{ .scale = scale };
    var instances: std.ArrayList(render.BillboardInstance) = .empty;
    defer instances.deinit(state.gpa);
    for (nodes) |sn| {
        if (sn.damage != damage) continue;
        if (group) |g| if (sn.group != g) continue;
        const node = state.sprite_lib.node(sn.name) orelse continue;
        const sprite = state.sprite_lib.sprite(node.sprite) orelse continue;
        try instances.append(state.gpa, .{
            .position = sn.position,
            .size = .{ node.extent()[0] / m.scale, node.extent()[1] / m.scale },
            .sprite = sprite,
            .color = .{ node.colour[0], node.colour[1], node.colour[2], 1 },
            .animation = state.sprite_lib.animation(node.animation),
        });
    }
    return state.renderer.makeBillboards(state.io, &state.textures, instances.items);
}

pub fn localParticlesGroup(m: *const ModelEntry, group: armada.model.DamageGroup) !render.GpuBillboards {
    return localParticlesFiltered(m, @tagName(group), true, group);
}

pub fn localParticles(m: *const ModelEntry, label: []const u8, damage: bool) !render.GpuBillboards {
    return localParticlesFiltered(m, label, damage, null);
}

pub fn localParticlesFiltered(m: *const ModelEntry, label: []const u8, damage: bool, group: ?armada.model.DamageGroup) !render.GpuBillboards {
    var emitters: std.ArrayList(render.ParticleEmitter) = .empty;
    defer emitters.deinit(state.gpa);
    for (m.emitters, 0..) |em, k| {
        if (em.damage != damage) continue;
        if (group) |g| if (em.group != g) continue;
        const def = state.sprite_lib.emitter(em.name) orelse continue;
        try emitters.append(state.gpa, .{
            .position = em.position,
            .direction = math.normalize(em.direction),
            .def = def,
            .scale = 1 / m.scale,
            .seed = std.hash.Wyhash.hash(k, label),
        });
    }
    return state.renderer.makeParticles(state.io, &state.textures, &state.sprite_lib, emitters.items);
}

/// A billboard effect (the transporter sparkle): the sprite node at the
/// object's centre moved its bounding radius towards the camera, so it
/// shows in front of the hull, as wide and high as that radius
/// (ST3D_Instance::RenderSpriteNodeEffect 0x62ebd0), playing the
/// sprite's texture flipbook.
pub fn drawBillboardEffect(m: *const MapState, p: *const Placed, name: []const u8, view_proj: math.Mat4) void {
    const r = modelRadius(p);
    const centre = entityPosition(m, p.entity);
    const to_eye = math.normalize(math.sub(state.camera.eye(), centre));
    drawSpriteAt(name, math.add(centre, math.scale(to_eye, r)), r / 2, view_proj, 1);
}

/// The billboard effect on `e`: one a script set, else the transporter
/// sparkle while it sends crew or receives them (Craft::StartTransport
/// 0x4c7a90 puts the sender's race transportSprite on both ends; a
/// billboard already there stays).
pub fn billboardOf(m: *const MapState, e: *const sim.Entity) ?[]const u8 {
    if (e.billboard.len > 0) return e.billboard;
    if (e.transporting != 0) return transportSpriteOf(m, e);
    for (m.world.entities.items) |*o| if (o.alive and o.transporting == e.id) return transportSpriteOf(m, o);
    return null;
}

fn transportSpriteOf(m: *const MapState, e: *const sim.Entity) []const u8 {
    const team: usize = @intCast(std.math.clamp(e.team, 0, sim.economy.max_teams - 1));
    return m.world.race_crew[team].transportSprite();
}

/// A camera-facing quad of sprite node `name` (animated, `anim_speed`
/// times its own rate) centred on `centre`, `half` its half size.
pub fn drawSpriteAt(name: []const u8, centre: math.Vec3, half: f32, view_proj: math.Mat4, anim_speed: f32) void {
    drawSpriteAtTint(name, centre, half, view_proj, anim_speed, .{ 1, 1, 1 });
}

/// As drawSpriteAt, the sprite node's colour times `tint`.
pub fn drawSpriteAtTint(name: []const u8, centre: math.Vec3, half: f32, view_proj: math.Mat4, anim_speed: f32, tint: [3]f32) void {
    const node = state.sprite_lib.node(name) orelse return;
    const sp = state.sprite_lib.sprite(node.sprite) orelse return;
    const tex = state.renderer.textureEntry(state.io, &state.textures, sp.texture);
    var uv = sp.uv(tex.width, tex.height);
    if (state.sprite_lib.animation(sp.anim)) |anim| if (anim.field == .offset and anim.key_count > 0 and anim.length > 0) {
        // Frame by frame through the texture: down a column, across a row
        // or through a square grid, one sprite-sized step at a time.
        const n = anim.key_count;
        const frame: u32 = @intFromFloat(@mod(state.time * anim_speed / anim.length * @as(f32, @floatFromInt(n)), @as(f32, @floatFromInt(n))));
        const side: u32 = @max(1, std.math.sqrt(n));
        const cell: [2]u32 = switch (anim.auto) {
            .column => .{ 0, frame },
            .row => .{ frame, 0 },
            .square => .{ frame % side, frame / side },
            .none => .{ 0, 0 },
        };
        const du = uv[2] - uv[0];
        const dv = uv[3] - uv[1];
        uv = .{ uv[0] + du * @as(f32, @floatFromInt(cell[0])), uv[1] + dv * @as(f32, @floatFromInt(cell[1])), uv[2] + du * @as(f32, @floatFromInt(cell[0])), uv[3] + dv * @as(f32, @floatFromInt(cell[1])) };
    };
    const to_eye = math.normalize(math.sub(state.camera.eye(), centre));
    const right = math.scale(math.normalize(math.cross(.{ 0, 1, 0 }, to_eye)), half);
    const up = math.scale(math.normalize(math.cross(to_eye, right)), half);
    const c: [3]f32 = .{ node.colour[0] * tint[0], node.colour[1] * tint[1], node.colour[2] * tint[2] };
    state.renderer.drawQuad(view_proj, .{
        math.sub(math.sub(centre, right), up),
        math.sub(math.add(centre, right), up),
        math.add(math.add(centre, right), up),
        math.add(math.sub(centre, right), up),
    }, tex, uv, .{ c[0], c[1], c[2], 1 });
}

/// A puff of a colony pod's trail.
/// A particle a pod's emitter left behind (render coordinates).
pub const TrailPuff = struct {
    position: math.Vec3,
    velocity: math.Vec3,
    born: f32,
    life: f32,
    /// Sprite node (or plain sprite) the emitter names.
    node: []const u8,
    colour: [3]f32,
    /// Size growth per second (`expansion_rate`).
    grow: f32,
};

/// One trail particle: its sprite node, its colour animation played over
/// the particle's age (a colour animation replaces the node's colour),
/// moving at the emitter's velocity and growing at its expansion rate.
pub fn drawTrailPuff(puff: TrailPuff, view_proj: math.Mat4, view: math.Mat4) void {
    const age = state.time - puff.born;
    var size: f32 = 1;
    var colour: [3]f32 = .{ 1, 1, 1 };
    var sp: armada.sprites.Sprite = undefined;
    if (state.sprite_lib.node(puff.node)) |n| {
        sp = state.sprite_lib.sprite(n.sprite) orelse return;
        size = @max(n.extent()[0], n.extent()[1]);
        colour = n.colour;
        if (state.sprite_lib.animation(n.animation)) |an| {
            const st = an.evaluate(age);
            if (!st.visible) return;
            if (an.field == .colour) colour = st.tint;
        }
    } else sp = state.sprite_lib.sprite(puff.node) orelse state.sprite_lib.sprite("particle") orelse return;
    const tex = state.renderer.textureEntry(state.io, &state.textures, sp.texture);
    const uv = sp.uv(tex.width, tex.height);
    const c: [3]f32 = .{ colour[0] * puff.colour[0], colour[1] * puff.colour[1], colour[2] * puff.colour[2] };
    // The quad pipeline blends by alpha; a fade towards black is drawn as
    // a fade out, as additive blending would show it.
    const bright = @max(c[0], @max(c[1], c[2]));
    if (bright <= 0.004) return;
    const half = (size + puff.grow * age) / 2;
    const centre = math.add(puff.position, math.scale(puff.velocity, age));
    const rx = math.scale(.{ view[0], view[4], view[8] }, half);
    const uy = math.scale(.{ view[1], view[5], view[9] }, half);
    state.renderer.drawQuad(view_proj, .{ math.sub(math.sub(centre, rx), uy), math.sub(math.add(centre, rx), uy), math.add(math.add(centre, rx), uy), math.add(math.sub(centre, rx), uy) }, tex, uv, .{ c[0] / bright, c[1] / bright, c[2] / bright, bright });
}

/// Colony pods on their way down (their `shotGeometry` model, facing
/// the planet), in their team's colour, each leaving a trail of puffs in
/// its `shotColor` that fade over `spriteDuration` seconds.
pub fn drawPods(m: *const MapState, view_proj: math.Mat4, view: math.Mat4) void {
    // Trail: the pod model's emitters (a type-12 SOD node naming an
    // @emitter) leave their particles behind in the world as the pod flies.
    const since = state.pod_trail_time;
    state.pod_trail_time = state.time;
    for (m.world.pods.items) |pod| {
        if (pod.model.len == 0) continue;
        const model = modelFor(pod.model) orelse continue;
        const p = m.world.getConst(pod.planet) orelse continue;
        const h = std.math.atan2(p.position[0] - pod.position[0], p.position[2] - pod.position[2]);
        const frame = math.mul(stationFrame(pod.position, h), math.scaling(model.scale));
        for (model.emitters) |em| {
            if (em.damage) continue;
            const def = state.sprite_lib.emitter(em.name) orelse continue;
            const period = @max(def.firing_period, 0.02);
            const shots = @floor(state.time / period) - @floor(since / period);
            if (shots < 1) continue;
            const at = math.transformPoint(frame, em.position);
            const ahead = math.transformPoint(frame, math.add(em.position, em.direction));
            const dir = math.normalize(math.sub(ahead, at));
            state.pod_trail.append(state.gpa, .{
                .position = at,
                .velocity = math.scale(dir, def.velocity),
                .born = state.time,
                .life = @max(def.lifespan, 0.05),
                .node = if (def.sprite.len > 0) def.sprite else "particle",
                .colour = def.colour,
                .grow = def.expansion_rate,
            }) catch {};
        }
    }
    var k: usize = 0;
    while (k < state.pod_trail.items.len) {
        if (state.time - state.pod_trail.items[k].born >= state.pod_trail.items[k].life) {
            _ = state.pod_trail.swapRemove(k);
        } else k += 1;
    }
    for (state.pod_trail.items) |puff| drawTrailPuff(puff, view_proj, view);
    for (m.world.pods.items) |pod| {
        if (pod.model.len == 0) continue;
        const model = modelFor(pod.model) orelse continue;
        const gpu = &(model.gpu orelse continue);
        const p = m.world.getConst(pod.planet) orelse continue;
        const h = std.math.atan2(p.position[0] - pod.position[0], p.position[2] - pod.position[2]);
        var light = m.light;
        light.team = m.team_rgb[@intCast(std.math.clamp(pod.team, 0, sim.economy.max_teams - 1))];
        light.time = state.anim_time;
        state.renderer.drawModel(gpu, view_proj, math.mul(stationFrame(pod.position, h), math.scaling(model.scale)), model.chain_matrices, light, .solid);
    }
}

/// A warp jump (in or out) or a wormhole exit being shown.
pub const MotionFx = struct {
    entity: usize,
    start: f32,
    kind: enum { warp_in, warp_out, emerge },
};

/// How long the warp stretch and flash last (mWarpCheck clamps the
/// original's transition between 0.1 and 3 s by distance and speed).
pub const warp_fx_time: f32 = 0.6;

/// How long a ship takes to grow out of a wormhole's exit.
pub const emerge_time: f32 = 1.0;

/// CreateWarpSpriteEffect (0x59c380): a flash left at a point ahead of a
/// ship jumping to warp, as far as it goes while speeding up (up to 3 s
/// at warp speed); WarpSpriteEffect::Render (0x59ca40) shows it, as
/// big as (1 - |distance along the way| / that) x 2.5 x the ship's
/// bounding radius, until the ship is 2.5 radii past it.
pub const WarpFlash = struct {
    entity: usize,
    at: math.Vec3,
    dir: math.Vec3,
    reach: f32,
    radius: f32,
    start: f32,
};

pub fn startWarpFlash(m: *const MapState, i: usize) void {
    const e = &m.world.entities.items[i];
    const p = placedOf(m, @intCast(i + 1)) orelse return;
    const radius = (if (p.model.gpu) |g| g.radius else 20) * p.model.scale;
    const dir = toRender(.{ @sin(e.heading), 0, @cos(e.heading) });
    var reach = @max(e.movement.warp_speed, 100) * 1.0;
    if (e.goal) |g| reach = @min(reach, @max(sim.World.distance(e.position, g), radius * 2.5));
    reach = @max(reach, radius * 2.5);
    const pos = toRender(e.position);
    state.warp_flashes.append(state.gpa, .{ .entity = i, .at = math.add(pos, math.scale(dir, reach)), .dir = dir, .reach = reach, .radius = radius, .start = state.time }) catch {};
}

pub fn drawWarpFlashes(m: *const MapState, view_proj: math.Mat4) void {
    const eye = state.camera.eye();
    var k: usize = 0;
    while (k < state.warp_flashes.items.len) {
        const f = state.warp_flashes.items[k];
        const e = &m.world.entities.items[f.entity];
        const pos = entityPosition(m, f.entity);
        const along = math.dot(math.sub(f.at, pos), f.dir);
        if (!e.alive or along <= -2.5 * f.radius or state.time - f.start > 10) {
            _ = state.warp_flashes.swapRemove(k);
            continue;
        }
        k += 1;
        if (along >= f.reach or !shownToPlayer(m, f.entity)) continue;
        const half = (1 - @abs(along) / f.reach) * 2.5 * f.radius;
        const st = spriteFrame("warp_sprite", state.time - f.start, 0) orelse continue;
        const to_eye = math.normalize(math.sub(eye, f.at));
        const right = math.scale(math.normalize(math.cross(.{ 0, 1, 0 }, to_eye)), half);
        const up = math.scale(math.normalize(math.cross(to_eye, right)), half);
        state.renderer.drawQuad(view_proj, .{
            math.sub(math.sub(f.at, right), up),
            math.sub(math.add(f.at, right), up),
            math.add(math.add(f.at, right), up),
            math.add(math.sub(f.at, right), up),
        }, st.tex, st.uv, .{ 1, 1, 1, 1 });
    }
}

/// Notes warp jumps and wormhole exits after a simulation step.
pub fn collectMotionFx(m: *MapState) void {
    const n = m.world.entities.items.len;
    if (state.warp_was.items.len < n) {
        const old = state.warp_was.items.len;
        state.warp_was.resize(state.gpa, n) catch return;
        for (state.warp_was.items[old..], m.world.entities.items[old..]) |*w, e| w.* = e.warping;
    }
    for (m.world.entities.items, 0..) |e, i| {
        const was = state.warp_was.items[i];
        if (e.alive and e.warping != was) {
            state.motion_fx.append(state.gpa, .{ .entity = i, .start = state.time, .kind = if (e.warping) .warp_in else .warp_out }) catch {};
            if (e.warping) startWarpFlash(m, i);
            // cHoverCraftControlBase::mWarpCheck (0x4b3e96): the jump's
            // sound with its flash, warp_speed_in going in and
            // warp_speed_out coming out.
            if (shownToPlayer(m, i)) if (state.audio) |*a| {
                const sp = spatial(toRender(e.position));
                a.play(if (e.warping) "warp_speed_in.wav" else "warp_speed_out.wav", sp.gain, sp.pan);
            };
        }
        state.warp_was.items[i] = e.warping;
    }
    for (m.world.transits.items) |t| if (t.ship > 0) {
        state.motion_fx.append(state.gpa, .{ .entity = t.ship - 1, .start = state.time, .kind = .emerge }) catch {};
    };
    // Old ones go.
    var k: usize = 0;
    while (k < state.motion_fx.items.len) {
        const f = state.motion_fx.items[k];
        if (state.time - f.start > @max(warp_fx_time, emerge_time)) _ = state.motion_fx.swapRemove(k) else k += 1;
    }
}

/// The model's shape for warp and wormhole effects: a uniform scale, a
/// stretch along its length and the warp flash's size (0..1).
/// - Warp: the model stretches along its heading while jumping, as
///   WarpEffect (0x59bf40; PreRenderMesh moves the mesh's vertices along
///   the direction of travel by Craft +0x244/+0x248, which mWarpCheck
///   0x4b3ce0 drives over the transition), with the warp_sprite flash.
/// - Wormholes: a ship flying into an open mouth shrinks towards its
///   centre, and grows out of the exit.
pub const MotionShape = struct { scale: f32 = 1, stretch: f32 = 1, flash: f32 = 0 };

pub fn motionShape(m: *const MapState, idx: usize) ?MotionShape {
    const e = &m.world.entities.items[idx];
    var out: MotionShape = .{};
    var any = false;
    for (state.motion_fx.items) |f| if (f.entity == idx) {
        const t = state.time - f.start;
        switch (f.kind) {
            .warp_in, .warp_out => if (t < warp_fx_time) {
                const k = t / warp_fx_time;
                // In: stretches out to 3x; out: back from 3x.
                const s = if (f.kind == .warp_in) k else 1 - k;
                out.stretch = 1 + 2 * @sin(s * std.math.pi * 0.5);
                out.flash = 1 - k;
                any = true;
            },
            .emerge => if (t < emerge_time) {
                out.scale = @max(t / emerge_time, 0.05);
                any = true;
            },
        }
    };
    // At warp the ship stays stretched (Craft +0x244 stays set while
    // warping), once the stretch-out above is done.
    if (e.warping) {
        var ramping = false;
        for (state.motion_fx.items) |f| if (f.entity == idx and f.kind == .warp_in and state.time - f.start < warp_fx_time) {
            ramping = true;
        };
        if (!ramping) {
            out.stretch = 3;
            any = true;
        }
    }
    // A colony ship going down into its planet shrinks on the way.
    if (e.duty == .land) {
        out.scale = @min(out.scale, m.world.landingScale(e));
        any = true;
    }
    // A collapsing wormhole shrinks to nothing.
    if (e.wormhole_state == .collapsing) {
        const time = if (e.object_type) |t| t.wormhole_time else 2;
        out.scale = @min(out.scale, std.math.clamp(e.wormhole_timer / @max(time, 0.1), 0.01, 1));
        any = true;
    }
    // Through a wormhole (SetScaleEffect): longer by the stretch,
    // narrower by its inverse.
    if (e.stretch != 1 and e.stretch > 0) {
        out.scale = @min(out.scale, 1 / e.stretch);
        out.stretch *= e.stretch * e.stretch;
        any = true;
    }
    return if (any) out else null;
}

/// A shield flash: the ordnance's shield model (`shieldGeometryName`,
/// default xshldx01) around the ship, turned towards where the shot came
/// from, for `shieldDuration` seconds; xshlddie when the shields collapse
/// (ShieldEffect::CreateShieldHit; ShieldsDown).
pub const ShieldFx = struct {
    entity: usize,
    /// Direction towards the shooter in the ship's own frame (render
    /// space, heading removed).
    local_dir: math.Vec3,
    geometry: [16]u8 = @splat(0),
    geometry_len: u8 = 0,
    age: f32 = 0,
    duration: f32,
    /// The ship's shields (0..1) when hit, for the colour; -1: white.
    strength: f32 = -1,
};

pub fn collectShieldHits(m: *MapState) void {
    for (m.world.hits.items) |h| {
        if (!h.shield and !h.shields_down) continue;
        const idx = h.target - 1;
        const e = m.world.entities.items[idx];
        var dir: math.Vec3 = .{ 0, 0, 1 };
        if (h.from) |f| if (placedOf(m, h.target)) |p| {
            const d = toRender(.{ f[0] - e.position[0], f[1] - e.position[1], f[2] - e.position[2] });
            if (math.dot(d, d) > 1e-6) {
                const ax = axes(p);
                dir = math.normalize(.{ math.dot(d, ax[0]), math.dot(d, ax[1]), math.dot(d, ax[2]) });
            }
        };
        const name: []const u8 = if (h.shields_down) "xshlddie" else if (h.geometry.len > 0) h.geometry else "xshldx01";
        // One flash per ship and model at a time: a new hit restarts it.
        var fx: ?*ShieldFx = null;
        for (state.shield_fx.items) |*o| if (o.entity == idx and std.mem.eql(u8, o.geometry[0..o.geometry_len], name)) {
            fx = o;
        };
        if (fx == null) {
            state.shield_fx.append(state.gpa, .{ .entity = idx, .local_dir = dir, .duration = 1 }) catch return;
            fx = &state.shield_fx.items[state.shield_fx.items.len - 1];
        }
        const f = fx.?;
        const n = @min(name.len, f.geometry.len);
        @memcpy(f.geometry[0..n], name[0..n]);
        f.geometry_len = @intCast(n);
        f.local_dir = dir;
        f.age = 0;
        // ShieldHit::ShieldHit (0x473ca0) keeps Craft::GetShields at the
        // hit; -1 for anything else.
        const max_sh = m.world.maxShields(&e);
        const craft = if (e.object_type) |ty| ty.kind == .ship or sim.types.isStation(ty.kind) else false;
        f.strength = if (craft and max_sh > 0) std.math.clamp(e.shields / max_sh, 0, 1) else -1;
        f.duration = if (h.shields_down) 1.5 else @max(h.duration, 0.1);
    }
}

/// Unit axes of a placed model's frame (render space).
/// The shield ellipsoid's frame (GameObjectClass::InitShieldMatrices
/// 0x4cda70): centred on the model's bounding box, its semi-axes sqrt 3
/// times half the box on each of the object's axes, so it passes through
/// the box's corners. Maps the unit sphere onto the ellipsoid; each
/// semi-axis (world units) is at least `min` and then times `grow`.
pub fn shieldFrame(p: *const Placed, min: f32, grow: f32) math.Mat4 {
    const gpu = p.model.gpu orelse return math.mul(math.translation(placedPosition(p)), math.scaling(modelRadius(p)));
    const centre = math.transformPoint(p.matrix, gpu.center);
    var out: math.Mat4 = math.scaling(1);
    for (0..3) |i| {
        const col: math.Vec3 = .{ p.matrix[i * 4], p.matrix[i * 4 + 1], p.matrix[i * 4 + 2] };
        const len = @sqrt(math.dot(col, col));
        const semi = @max(gpu.half_extent[i] * @sqrt(3.0) * len, min) * grow;
        const unit = if (len > 0) math.scale(col, 1 / len) else col;
        for (0..3) |j| out[i * 4 + j] = unit[j] * semi;
    }
    out[12] = centre[0];
    out[13] = centre[1];
    out[14] = centre[2];
    return out;
}

pub fn axes(p: *const Placed) [3]math.Vec3 {
    return .{
        math.normalize(.{ p.matrix[0], p.matrix[1], p.matrix[2] }),
        math.normalize(.{ p.matrix[4], p.matrix[5], p.matrix[6] }),
        math.normalize(.{ p.matrix[8], p.matrix[9], p.matrix[10] }),
    };
}

/// A Ferengi scavenger's tractor beam on the derelict it tows: the
/// tractor ordnance's shot geometry (tracbm.odf `shotGeometry`, wtractor,
/// read at run time) from the scavenger to the derelict. The model runs
/// 5 units down -z; it is stretched to the distance and widened by
/// `radiusScale`.
pub fn drawTractors(m: *const MapState, view_proj: math.Mat4) void {
    const look = tractorLook() orelse return;
    const model = modelFor(look.geometry) orelse return;
    const gpu = &(model.gpu orelse return);
    for (m.world.entities.items, 0..) |e, i| {
        if (!e.alive) continue;
        const s = e.salvage orelse continue;
        if (!s.towing) continue;
        const tid = s.target orelse continue;
        if (tid == 0 or tid > m.world.entities.items.len) continue;
        const t = &m.world.entities.items[tid - 1];
        if (!t.alive) continue;
        if (!e.visibleTo(1) and !t.visibleTo(1)) continue;
        const from = entityPosition(m, i);
        const to = entityPosition(m, t.id - 1);
        const d = math.sub(to, from);
        const len = @sqrt(math.dot(d, d));
        if (len < 1) continue;
        const z = math.scale(d, -1 / len);
        const up: math.Vec3 = if (@abs(z[1]) > 0.95) .{ 1, 0, 0 } else .{ 0, 1, 0 };
        const x = math.normalize(math.cross(up, z));
        const y = math.cross(z, x);
        const w = look.radius_scale;
        const k = len / 5;
        const matrix: math.Mat4 = .{ x[0] * w, x[1] * w, x[2] * w, 0, y[0] * w, y[1] * w, y[2] * w, 0, z[0] * k, z[1] * k, z[2] * k, 0, from[0], from[1], from[2], 1 };
        const light: render.Light = .{ .time = state.anim_time };
        state.renderer.drawModel(gpu, view_proj, matrix, model.chain_matrices, light, .solid);
        state.renderer.drawModel(gpu, view_proj, matrix, model.chain_matrices, light, .additive);
    }
}

/// The tractor beam ordnance's look, read once from its ODF.
pub fn tractorLook() ?struct { geometry: []const u8, radius_scale: f32 } {
    const S = struct {
        var done = false;
        var geometry: [32]u8 = undefined;
        var len: usize = 0;
        var radius_scale: f32 = 1;
    };
    if (!S.done) {
        S.done = true;
        if (state.odfs.resolve(state.gpa, "tracbm")) |obj_const| {
            var obj = obj_const;
            defer armada.odf.deinitObject(&obj, state.gpa);
            if (obj.getString("shotGeometry")) |g| {
                var name = g;
                if (std.ascii.endsWithIgnoreCase(name, ".sod")) name = name[0 .. name.len - 4];
                S.len = @min(name.len, S.geometry.len);
                _ = std.ascii.lowerString(S.geometry[0..S.len], name[0..S.len]);
            }
            S.radius_scale = obj.getFloat("radiusScale") orelse 1;
        } else |_| {}
    }
    if (S.len == 0) return null;
    return .{ .geometry = S.geometry[0..S.len], .radius_scale = S.radius_scale };
}

/// A station under construction (BuildingEffect, 0x469490-0x46a6a0).
pub const BuildingFx = struct {
    entity: usize,
    /// Faces whose edges already got a spark.
    faces: u32,
};

/// A welding spark running along one built edge (WeldingEdge): model
/// space ends, `t` 0..1 along it.
pub const Weld = struct {
    entity: usize,
    from: math.Vec3,
    to: math.Vec3,
    t: f32 = 0,
};

/// Faces of a station shown at its build progress: progress x the
/// model's face count, in model order (BuildingEffect::UpdateConstruction
/// 0x469cc0; Render 0x469660 passes it to SetRenderFaceLimit).
pub fn builtFaces(p: *const Placed, e: *const sim.Entity) u32 {
    const total = p.model.gpu.?.faceCount();
    const frac = std.math.clamp(e.construction, 0, 1);
    return @intFromFloat(@floor(frac * @as(f32, @floatFromInt(total))));
}

/// Faces to draw while an object is built or taken apart, else null.
/// Recycling runs the build backwards: what is left of the
/// deconstruction time x the face count (BuildingEffect::
/// StartDeconstruction 0x469b00 from Craft::BeginRecycle,
/// UpdateDeconstruction 0x46a2f0), ships at their yard as well as
/// stations.
pub fn visibleFaces(p: *const Placed, e: *const sim.Entity) ?u32 {
    if (p.model.gpu == null) return null;
    if (!e.complete()) return builtFaces(p, e);
    const left = sim.World.recycleRemaining(e) orelse return null;
    const total = p.model.gpu.?.faceCount();
    return @intFromFloat(@floor(left * @as(f32, @floatFromInt(total))));
}

/// Moves the welding sparks of stations under construction and draws
/// them. Each newly shown face adds a spark on its first edge
/// (AddNewWeldingEdges 0x46a380; edges shared by faces get one); it runs
/// from one end to the other at `weldingSpeed` per second and goes
/// (Simulate 0x469490), drawn as the `weldingSpriteName` sprite scaled
/// by `weldingRadius` at `weldingAnimSpeed` (Render 0x469660).
pub fn drawWelds(m: *const MapState, view_proj: math.Mat4) void {
    const dt: f32 = @floatCast(sapp.frameDuration());
    // Stations that are no longer under construction.
    var i: usize = 0;
    while (i < state.building_fx.items.len) {
        const b = state.building_fx.items[i];
        const e = &m.world.entities.items[b.entity];
        const pi = placedIndexOf(m, @intCast(b.entity + 1));
        if (!e.alive or pi == null or visibleFaces(&m.placed.items[pi.?], e) == null) {
            _ = state.building_fx.swapRemove(i);
            continue;
        }
        i += 1;
    }
    for (m.placed.items) |*p| {
        const e = &m.world.entities.items[p.entity];
        if (!e.alive) continue;
        const shown = visibleFaces(p, e) orelse continue;
        var fx: ?*BuildingFx = null;
        for (state.building_fx.items) |*b| if (b.entity == p.entity) {
            fx = b;
        };
        if (fx == null) {
            state.building_fx.append(state.gpa, .{ .entity = p.entity, .faces = shown }) catch continue;
            continue;
        }
        const b = fx.?;
        const verts = p.model.vertices;
        const idx = p.model.indices;
        // Faces that came (building) or went (recycling) since last
        // frame get sparks.
        var f = @min(b.faces, shown);
        const end = @max(b.faces, shown);
        // A long frame (or a save loaded mid-build) adds at most a few
        // hundred sparks.
        if (end > f + 256) f = end - 256;
        while (f < end and (f + 1) * 3 <= idx.len) : (f += 1) {
            const a = verts[idx[f * 3]].position;
            const c = verts[idx[f * 3 + 1]].position;
            var dup = false;
            for (state.welds.items) |w| if (w.entity == p.entity and
                ((eql3(w.from, a) and eql3(w.to, c)) or (eql3(w.from, c) and eql3(w.to, a))))
            {
                dup = true;
                break;
            };
            if (!dup) state.welds.append(state.gpa, .{ .entity = p.entity, .from = a, .to = c }) catch break;
        }
        b.faces = shown;
    }
    i = 0;
    while (i < state.welds.items.len) {
        const w = &state.welds.items[i];
        const e = &m.world.entities.items[w.entity];
        const t = e.object_type;
        const speed = if (t) |ty| ty.welding.speed else 1;
        w.t += dt * speed;
        if (w.t >= 1 or !e.alive) {
            _ = state.welds.swapRemove(i);
            continue;
        }
        i += 1;
        if (e.team != 1 and !shownToPlayer(m, w.entity)) continue;
        const pi = placedIndexOf(m, @intCast(w.entity + 1)) orelse continue;
        const p = &m.placed.items[pi];
        const local = math.add(w.from, math.scale(math.sub(w.to, w.from), w.t));
        const at = math.transformPoint(p.matrix, local);
        const look = if (t) |ty| ty.welding else sim.types.Welding{};
        const node = state.sprite_lib.node(look.sprite) orelse continue;
        const ext = node.extent();
        drawSpriteAt(look.sprite, at, @max(ext[0], ext[1]) / 2 * look.radius, view_proj, look.anim_speed);
    }
}

/// A worker bee (BeeColony::Bee): leaves its construction ship from one
/// of `workerBeeHardpoints`, flies to a spot on the part of the station
/// built so far (BuildingEffect::GetRandomWeldLocation 0x46a150: a
/// random point on the shown faces, at least the first 10), welds it
/// with the `weldingBeamSprite` beam for `timeWelding` seconds, picks
/// the next spot, and flies home when the station is done (WorkerBee
/// 0x475840-0x475e60, BeeColony::Simulate 0x467db0). Render space.
pub const Bee = struct {
    ship: usize,
    station: usize,
    slot: u8,
    pos: math.Vec3,
    /// Model-space point on the station being welded.
    spot: math.Vec3 = .{ 0, 0, 0 },
    phase: enum { fly, weld, home } = .fly,
    timer: f32 = 0,
};

/// How fast bees fly (BeeColony::DetermineBeePosition 0x468590).
pub const bee_speed: f32 = 80;

pub fn beeHome(m: *const MapState, ship_index: usize, slot: u8) math.Vec3 {
    const pi = placedIndexOf(m, @intCast(ship_index + 1)) orelse return entityPosition(m, ship_index);
    const p = &m.placed.items[pi];
    const e = &m.world.entities.items[ship_index];
    const cfg = (e.object_type orelse return placedPosition(p)).bees orelse return placedPosition(p);
    if (slot < cfg.hardpoints.len) for (p.model.hardpoints) |hp| if (std.ascii.eqlIgnoreCase(hp.name, cfg.hardpoints[slot])) {
        return math.transformPoint(p.matrix, hp.position);
    };
    return placedPosition(p);
}

pub fn beeSpot(m: *const MapState, station_index: usize) ?math.Vec3 {
    const pi = placedIndexOf(m, @intCast(station_index + 1)) orelse return null;
    const p = &m.placed.items[pi];
    const st = &m.world.entities.items[station_index];
    const idx = p.model.indices;
    const verts = p.model.vertices;
    const total: u32 = @intCast(idx.len / 3);
    if (total == 0) return null;
    const shown = visibleFaces(p, st) orelse total;
    const n = @min(total, @max(shown, 10));
    const f = state.bee_rng.random().uintLessThan(u32, n);
    const a = verts[idx[f * 3]].position;
    const b = verts[idx[f * 3 + 1]].position;
    const c = verts[idx[f * 3 + 2]].position;
    return math.scale(math.add(math.add(a, b), c), 1.0 / 3.0);
}

pub fn drawBees(m: *const MapState, view_proj: math.Mat4) void {
    const dt: f32 = @floatCast(sapp.frameDuration());
    // New bees for construction ships building a station.
    for (m.world.entities.items, 0..) |*e, i| {
        if (!e.alive) continue;
        const cfg = (e.object_type orelse continue).bees orelse continue;
        const j = e.job orelse continue;
        const sid = j.station orelse continue;
        const st = m.world.getConst(sid) orelse continue;
        if (!st.alive or st.complete()) continue;
        if (sim.World.distance(e.position, st.position) > sim.construct_reach * 1.5) continue;
        var have: u8 = 0;
        for (state.bees.items) |b| {
            if (b.ship == i and b.phase != .home) have += 1;
        }
        var slot = have;
        while (slot < cfg.count) : (slot += 1) {
            const spot = beeSpot(m, sid - 1) orelse break;
            state.bees.append(state.gpa, .{ .ship = i, .station = sid - 1, .slot = slot, .pos = beeHome(m, i, slot), .spot = spot }) catch break;
        }
    }
    var k: usize = 0;
    while (k < state.bees.items.len) {
        const b = &state.bees.items[k];
        const ship = &m.world.entities.items[b.ship];
        const st = &m.world.entities.items[b.station];
        const cfg = if (ship.object_type) |t| t.bees else null;
        if (!ship.alive or cfg == null) {
            _ = state.bees.swapRemove(k);
            continue;
        }
        const working = st.alive and !st.complete() and if (ship.job) |j| (j.station orelse 0) == b.station + 1 else false;
        if (!working) b.phase = .home;
        const spi = placedIndexOf(m, @intCast(b.station + 1));
        const spot_world: math.Vec3 = if (spi) |x| math.transformPoint(m.placed.items[x].matrix, b.spot) else b.pos;
        const target = switch (b.phase) {
            .home => beeHome(m, b.ship, b.slot),
            else => blk: {
                // Hover just off the surface, outside the station.
                const centre = entityPosition(m, b.station);
                const out = math.sub(spot_world, centre);
                const len = @sqrt(math.dot(out, out));
                break :blk if (len > 1) math.add(spot_world, math.scale(out, 15 / len)) else spot_world;
            },
        };
        const d = math.sub(target, b.pos);
        const dist = @sqrt(math.dot(d, d));
        switch (b.phase) {
            .fly, .home => if (dist <= bee_speed * dt) {
                b.pos = target;
                if (b.phase == .home) {
                    _ = state.bees.swapRemove(k);
                    continue;
                }
                b.phase = .weld;
                b.timer = cfg.?.time_welding;
            } else {
                b.pos = math.add(b.pos, math.scale(d, bee_speed * dt / dist));
            },
            .weld => {
                b.timer -= dt;
                if (b.timer <= 0) {
                    b.spot = beeSpot(m, b.station) orelse b.spot;
                    b.phase = .fly;
                }
            },
        }
        k += 1;
        if (ship.team != 1 and !shownToPlayer(m, b.ship)) continue;
        // The bee.
        if (modelFor(cfg.?.model)) |model| if (model.gpu) |*gpu| {
            var light = m.light;
            light.team = modelColour(m, ship);
            light.time = state.anim_time;
            const matrix = math.mul(math.translation(b.pos), math.scaling(model.scale));
            state.renderer.drawModel(gpu, view_proj, matrix, model.chain_matrices, light, .solid);
            state.renderer.drawModel(gpu, view_proj, matrix, model.chain_matrices, light, .additive);
        };
        // Its welding beam while at a spot.
        if (b.phase == .weld) if (spriteTexture(cfg.?.beam_sprite)) |stx| {
            const dir = math.sub(spot_world, b.pos);
            const side = math.scale(math.normalize(math.cross(dir, math.sub(state.camera.eye(), b.pos))), @max(cfg.?.beam_width, 0.5));
            state.renderer.drawQuad(view_proj, .{ math.sub(b.pos, side), math.sub(spot_world, side), math.add(spot_world, side), math.add(b.pos, side) }, stx.tex, stx.uv, .{ 1, 1, 1, 1 });
        };
    }
}

pub fn eql3(a: math.Vec3, b: math.Vec3) bool {
    return a[0] == b[0] and a[1] == b[1] and a[2] == b[2];
}

pub fn drawShieldFx(m: *const MapState, view_proj: math.Mat4) void {
    var i: usize = 0;
    while (i < state.shield_fx.items.len) {
        const fx = &state.shield_fx.items[i];
        fx.age += @floatCast(sapp.frameDuration());
        const e = m.world.entities.items[fx.entity];
        if (fx.age >= fx.duration or !e.alive) {
            _ = state.shield_fx.swapRemove(i);
            continue;
        }
        i += 1;
        if (!e.visibleTo(1)) continue;
        const p = placedOf(m, @intCast(fx.entity + 1)) orelse continue;
        const model = modelFor(fx.geometry[0..fx.geometry_len]) orelse continue;
        const gpu = &(model.gpu orelse continue);
        // The shield model (a cap on the -z side of its sphere) fills the
        // ship's shield ellipsoid, the cap turned towards the hit (in the
        // ship's frame).
        const z = math.scale(math.normalize(fx.local_dir), -1);
        const up: math.Vec3 = if (@abs(z[1]) > 0.95) .{ 1, 0, 0 } else .{ 0, 1, 0 };
        const x = math.normalize(math.cross(up, z));
        const y = math.cross(z, x);
        const k = 1 / @max(gpu.radius, 1e-3);
        const turn: math.Mat4 = .{ x[0] * k, x[1] * k, x[2] * k, 0, y[0] * k, y[1] * k, y[2] * k, 0, z[0] * k, z[1] * k, z[2] * k, 0, 0, 0, 0, 1 };
        const matrix = math.mul(shieldFrame(p, 0, 1), turn);
        const fade = 1 - fx.age / fx.duration;
        // ShieldHit::DrawShield (0x474070): white without a strength, else
        // (1 - shields, shields, 0): green when full, red when nearly gone.
        const s = fx.strength;
        const base: [3]f32 = if (s < 0) .{ 1, 1, 1 } else .{ 1 - s, s, 0 };
        const c: [3]f32 = .{ base[0] * fade, base[1] * fade, base[2] * fade };
        state.renderer.drawModel(gpu, view_proj, matrix, model.chain_matrices, .{ .ghost = c, .time = state.anim_time }, .additive);
    }
}

/// Ion storms: their model added onto the scene in the storm's glow
/// colour (mionstm red/green/blue_glow), turning slowly and growing in
/// over its first seconds (ScalingCount x ScalingStepSize), fading out at
/// the end.
pub fn drawStorms(m: *const MapState, view_proj: math.Mat4) void {
    for (m.world.storms.items) |st| {
        if (st.delay > 0) continue;
        const model = modelFor(if (st.odf.len > 0) st.odf else "mionstm") orelse continue;
        const gpu = &(model.gpu orelse continue);
        const grow = @min(st.age / 3.4, 1);
        const fade = @min(st.life / 2, 1);
        const k = @max(grow * fade, 0.05);
        const colour: [3]f32 = .{ 0.5 * k, 0.2 * k, 0.2 * k };
        const spin = math.rotationY(st.age * 0.3);
        const matrix = math.mul(math.translation(toRender(st.position)), math.mul(spin, math.scaling(model.scale * (0.2 + 0.8 * grow))));
        state.renderer.drawModel(gpu, view_proj, matrix, model.chain_matrices, .{ .ghost = colour, .time = state.anim_time }, .additive);
    }
}

/// The particle art of special weapon effects (TimedSpecialObjectEffect's
/// ST3D_Instance of `particleArt`): the SOD's emitters at the craft, in
/// the SOD's own size, while the effect lasts.
pub fn drawEffectArt(m: *const MapState, view_proj: math.Mat4, view: math.Mat4) void {
    for (m.placed.items) |*p| {
        const e = &m.world.entities.items[p.entity];
        if (!e.alive or e.art.len == 0) continue;
        const pt = effectArt(e.art) orelse continue;
        const model = modelFor(e.art) orelse continue;
        const matrix = math.mul(math.translation(placedPosition(p)), math.scaling(model.scale));
        state.renderer.drawParticles(pt, math.mul(view_proj, matrix), math.mul(view, matrix), state.time);
    }
}

pub fn effectArt(name: []const u8) ?*const render.GpuBillboards {
    var buf: [64]u8 = undefined;
    if (name.len > buf.len) return null;
    const key = std.ascii.lowerString(buf[0..name.len], name);
    if (state.effect_art.getPtr(key)) |v| return if (v.*) |*pt| pt else null;
    const built: ?render.GpuBillboards = if (modelFor(key)) |model| (localParticles(model, key, false) catch null) else null;
    const owned = state.gpa.dupe(u8, key) catch return null;
    state.effect_art.put(state.gpa, owned, built) catch {
        state.gpa.free(owned);
        return null;
    };
    const v = state.effect_art.getPtr(owned).?;
    return if (v.*) |*pt| pt else null;
}

/// Temporal displacements (TemporalDisplacement::Submit 0x586d40): the
/// ordnance's model at the point, scaled so its bounding sphere is the
/// effect's `Radius`, for the ordnance's life.
pub fn drawTemporals(m: *MapState, view_proj: math.Mat4) void {
    for (m.world.temporals.items) |t| {
        if (t.model.len == 0) continue;
        const model = modelFor(t.model) orelse continue;
        const gpu = &(model.gpu orelse continue);
        if (gpu.radius <= 0) continue;
        var light = m.light;
        light.time = state.anim_time;
        state.renderer.drawModel(gpu, view_proj, math.mul(math.translation(toRender(t.at)), math.scaling(t.radius / gpu.radius)), model.chain_matrices, light, .solid);
    }
}

/// Black holes from black hole generators (BlackHoleCreator::Submit
/// 0x573910): the ordnance's `shotGeometry` at the hole, scaled by
/// visualFactor x the current scale, from a scale of 0.01 on.
pub fn drawBlackHoleFx(m: *MapState, view_proj: math.Mat4) void {
    for (m.world.black_holes.items) |h| {
        if (h.scale < 0.01 or h.spec.model.len == 0) continue;
        const model = modelFor(h.spec.model) orelse continue;
        const gpu = &(model.gpu orelse continue);
        var light = m.light;
        light.time = state.anim_time;
        const k = model.scale * h.spec.visual_factor * h.scale;
        state.renderer.drawModel(gpu, view_proj, math.mul(math.translation(toRender(h.at)), math.scaling(k)), model.chain_matrices, light, .solid);
    }
}

/// Selected objects: SelectionEffect (0x599a70, Render 0x599e80) draws
/// the `select` model around each, fitted to the object (1.2 x its
/// shield ellipsoid, each axis at least 15, over the model's own radius;
/// ours fits the object's radius), additively in a flat colour: craft by
/// their team's relation to the player (enemy (0.7, 0, 1), neutral
/// (0, 0.7, 1), own and allied 0.6 grey) times
/// 0.25 + 0.2 sin(phase)(1 - health), the phase running at
/// 2 pi ((1 - health) 2 + health 0.2) per second, so damaged craft pulse;
/// other objects their team colour x 0.25. Both times the selection
/// opacity setting. The sprite circle and the ring are fallbacks.
pub fn drawSelection(m: *const MapState, view_proj: math.Mat4) void {
    const dt = @max(state.time - state.select_time, 0);
    state.select_time = state.time;
    const select = modelFor("select");
    const circle = spriteTexture("selectionCircle");
    for (m.selection.items) |i| {
        const p = &m.placed.items[i];
        const r = modelRadius(p);
        const c = placedPosition(p);
        if (select) |sm| if (sm.gpu) |*gpu| if (gpu.radius > 0) {
            const e = &m.world.entities.items[p.entity];
            const t = e.object_type;
            const craft = if (t) |tt| tt.kind == .ship or tt.kind == .starbase or tt.kind == .station or tt.kind == .shipyard else false;
            var colour: [3]f32 = undefined;
            if (craft) {
                const team = sim.World.ownerTeam(e);
                colour = if (team == 1 or m.world.alliedTeams(1, team)) .{ 0.6, 0.6, 0.6 } else if (team <= 0) .{ 0, 0.7, 1 } else .{ 0.7, 0, 1 };
                const health = if (t) |tt| (if (tt.max_health > 0) std.math.clamp(e.health / tt.max_health, 0, 1) else 1) else 1;
                const gop = state.select_phase.getOrPut(state.gpa, e.id) catch null;
                var phase: f32 = 0;
                if (gop) |g| {
                    if (!g.found_existing) g.value_ptr.* = 0;
                    g.value_ptr.* += 2 * std.math.pi * ((1 - health) * 2 + health * 0.2) * dt;
                    phase = g.value_ptr.*;
                }
                const k = @sin(phase) * (1 - health) * 0.2 + 0.25;
                colour = .{ colour[0] * k, colour[1] * k, colour[2] * k };
            } else {
                const tc = m.team_rgb[@intCast(std.math.clamp(e.team, 0, sim.economy.max_teams - 1))];
                colour = .{ tc[0] * 0.25, tc[1] * 0.25, tc[2] * 0.25 };
            }
            const o = link.settings.selectionOpacity();
            var light = m.light;
            light.ghost = .{ colour[0] * o, colour[1] * o, colour[2] * o };
            const shell = shieldFrame(p, 15, 1.2);
            const frame = math.mul(shell, math.scaling(1 / gpu.radius));
            state.renderer.drawModel(gpu, view_proj, frame, sm.chain_matrices, light, .additive);
            const tc = m.team_rgb[@intCast(std.math.clamp(e.team, 0, sim.economy.max_teams - 1))];
            drawSelectionRim(shell, view_proj, .{ tc[0], tc[1], tc[2] });
            continue;
        };
        if (circle) |ct| {
            const d = r * 1.15;
            const corners = [4]math.Vec3{ .{ c[0] - d, c[1], c[2] - d }, .{ c[0] + d, c[1], c[2] - d }, .{ c[0] + d, c[1], c[2] + d }, .{ c[0] - d, c[1], c[2] + d } };
            // SelectionEffect::Render scales the colour by the selection
            // opacity setting (profile +0x48); ours is tuned at its
            // default, 0.625.
            const k = link.settings.selectionOpacity() / 0.625;
            state.renderer.drawQuad(view_proj, corners, ct.tex, ct.uv, .{ 0.55 * k, 0.6 * k, 0.6 * k, 0.75 });
        } else state.renderer.drawLines(&state.ring, math.mul(view_proj, math.mul(math.translation(c), math.scaling(r * 1.2))));
        const e = m.world.entities.items[p.entity];
        // The move target's cross is ours, not the game's.
        if (build_options.debug) if (e.target) |t| state.renderer.drawLines(&state.cross, math.mul(view_proj, math.mul(math.translation(toRender(t)), math.scaling(r * 0.4))));
    }
}

/// A thick band in the team colour along the outline of the selection
/// shell (`shell` maps the unit sphere onto it), as the edge of the
/// selection oval shows in the game. Seen from the eye, the outline of
/// the unit sphere is the circle of points p with p . e = 1 (e: the eye
/// in sphere space); the band runs from it 8% of the way inwards, half
/// transparent (matched to the game's look).
pub fn drawSelectionRim(shell: math.Mat4, view_proj: math.Mat4, colour: [3]f32) void {
    const c: math.Vec3 = .{ shell[12], shell[13], shell[14] };
    var ax: [3]math.Vec3 = undefined;
    for (0..3) |i| ax[i] = .{ shell[i * 4], shell[i * 4 + 1], shell[i * 4 + 2] };
    const rel = math.sub(state.camera.eye(), c);
    var e: math.Vec3 = undefined;
    for (0..3) |i| {
        const l2 = math.dot(ax[i], ax[i]);
        if (l2 <= 0) return;
        e[i] = math.dot(rel, ax[i]) / l2;
    }
    const l2 = math.dot(e, e);
    if (l2 <= 1.0001) return;
    const centre = math.scale(e, 1 / l2);
    const radius = @sqrt(1 - 1 / l2);
    const n = math.normalize(e);
    const helper: math.Vec3 = if (@abs(n[1]) < 0.9) .{ 0, 1, 0 } else .{ 1, 0, 0 };
    const u = math.normalize(math.cross(n, helper));
    const v = math.cross(n, u);
    const toWorld = struct {
        pub fn f(a: [3]math.Vec3, origin: math.Vec3, q: math.Vec3) math.Vec3 {
            return math.add(origin, math.add(math.add(math.scale(a[0], q[0]), math.scale(a[1], q[1])), math.scale(a[2], q[2])));
        }
    }.f;
    const segments = 48;
    var outer: [segments + 1]math.Vec3 = undefined;
    var inner: [segments + 1]math.Vec3 = undefined;
    for (0..segments + 1) |k| {
        const a = @as(f32, @floatFromInt(k)) / segments * 2 * std.math.pi;
        const dir = math.add(math.scale(u, @cos(a)), math.scale(v, @sin(a)));
        outer[k] = toWorld(ax, c, math.add(centre, math.scale(dir, radius)));
        inner[k] = toWorld(ax, c, math.add(centre, math.scale(dir, radius * 0.92)));
    }
    const white = state.renderer.white;
    const o = link.settings.selectionOpacity() / 0.625;
    for (0..segments) |k| state.renderer.drawQuad(view_proj, .{ outer[k], outer[k + 1], inner[k + 1], inner[k] }, white, .{ 0, 0, 1, 1 }, .{ colour[0], colour[1], colour[2], std.math.clamp(0.5 * o, 0, 1) });
}

/// Maps the unit segment (0,0,0)-(0,0,1) onto a-b.
pub fn segment(a: math.Vec3, b: math.Vec3) math.Mat4 {
    return .{ 0, 0, 0, 0, 0, 0, 0, 0, b[0] - a[0], b[1] - a[1], b[2] - a[2], 0, a[0], a[1], a[2], 1 };
}

/// Where a weapon's shot leaves entity `index`: one of the weapon's
/// hardpoints (chosen by tick, so volleys alternate), else the centre.
/// Weapon::mBestOwnerHardpoint (0x66fd40): the weapon's hardpoint
/// nearest the target (render space), else the centre.
pub fn muzzle(m: *const MapState, index: usize, mount: u8, target: math.Vec3) math.Vec3 {
    const e = &m.world.entities.items[index];
    const weapons = e.weapons();
    if (mount >= weapons.len) return entityPosition(m, index);
    return hardpointNear(m, index, weapons[mount].hardpoint_names, target);
}

/// Of hardpoints `names` on entity `index`'s model, the one nearest
/// `target` (render space); the entity's centre when it has none.
pub fn hardpointNear(m: *const MapState, index: usize, names: []const []const u8, target: math.Vec3) math.Vec3 {
    const centre = entityPosition(m, index);
    if (names.len == 0) return centre;
    var best = centre;
    var best_d = std.math.inf(f32);
    for (m.placed.items) |*p| {
        if (p.entity != index) continue;
        for (names) |want| for (p.model.hardpoints) |hp| {
            if (!std.ascii.eqlIgnoreCase(hp.name, want)) continue;
            const at = math.transformPoint(p.matrix, hp.position);
            const d = math.sub(at, target);
            const dd = math.dot(d, d);
            if (dd < best_d) {
                best_d = dd;
                best = at;
            }
        };
        break;
    }
    return best;
}

/// The ordnance sprite's texture and UVs, if the sprite exists.
pub fn spriteTexture(name: []const u8) ?struct { tex: render.renderer.Texture, uv: [4]f32 } {
    if (name.len == 0) return null;
    const sp = state.sprite_lib.sprite(name) orelse return null;
    const tex = state.renderer.textureEntry(state.io, &state.textures, sp.texture);
    return .{ .tex = tex, .uv = sp.uv(tex.width, tex.height) };
}

/// Sprite `name` at `t` seconds into its texture flipbook (`@anim`, one
/// play every `duration` seconds, or the animation's own length when 0),
/// looping.
pub fn spriteFrame(name: []const u8, t: f32, duration: f32) ?struct { tex: render.renderer.Texture, uv: [4]f32 } {
    if (name.len == 0) return null;
    const sp = state.sprite_lib.sprite(name) orelse return null;
    const tex = state.renderer.textureEntry(state.io, &state.textures, sp.texture);
    var uv = sp.uv(tex.width, tex.height);
    if (state.sprite_lib.animation(sp.anim)) |anim| if (anim.field == .offset and anim.key_count > 0 and anim.length > 0) {
        const n = anim.key_count;
        const len = if (duration > 0) duration else anim.length;
        const frame: u32 = @min(@as(u32, @intFromFloat(@mod(@max(t, 0), len) / len * @as(f32, @floatFromInt(n)))), n - 1);
        const side: u32 = @max(1, std.math.sqrt(n));
        const cell: [2]u32 = switch (anim.auto) {
            .column => .{ 0, frame },
            .row => .{ frame, 0 },
            .square => .{ frame % side, frame / side },
            .none => .{ 0, 0 },
        };
        const du = uv[2] - uv[0];
        const dv = uv[3] - uv[1];
        const cu: f32 = @floatFromInt(cell[0]);
        const cv: f32 = @floatFromInt(cell[1]);
        uv = .{ uv[0] + du * cu, uv[1] + dv * cv, uv[2] + du * cu, uv[3] + dv * cv };
    };
    return .{ .tex = tex, .uv = uv };
}

/// ST3D_Sprite::RenderAsPolygon (0x63a810): a strip from `a` to `b`
/// facing the camera, `width` wide.
pub fn drawStrip(view_proj: math.Mat4, eye: math.Vec3, a: math.Vec3, b: math.Vec3, width: f32, tex: render.renderer.Texture, uv: [4]f32, colour: [4]f32) void {
    const across = math.cross(math.sub(a, eye), math.sub(b, eye));
    if (math.dot(across, across) < 1e-12) return;
    const side = math.scale(math.normalize(across), @max(width, 0.5) * 0.5);
    state.renderer.drawQuad(view_proj, .{ math.sub(a, side), math.sub(b, side), math.add(b, side), math.add(a, side) }, tex, uv, colour);
}

/// MiningBeam::Submit (0x57d1e0): the beam's model from the weapon's
/// hardpoint to the target's surface, scaled (radiusScale, radiusScale,
/// length / lengthScale) and pointing at the target. False when the
/// object has no such beam or its model is missing.
pub fn drawMineBeam(m: *const MapState, view_proj: math.Mat4, index: usize, target: usize) bool {
    const e = &m.world.entities.items[index];
    const t = e.object_type orelse return false;
    const mb = t.mine_beam orelse return false;
    // Fired every `period` seconds, each beam lasting `on`: mostly on,
    // briefly off; the sim mines only while it is on (World.beamOn).
    if (!sim.World.beamOn(e, m.world.tick)) return true;
    const model = modelFor(mb.model) orelse return false;
    const gpu = &(model.gpu orelse return false);
    // From the hardpoint (render space), else the centre.
    var from = entityPosition(m, index);
    if (mb.hardpoint.len > 0) for (m.placed.items) |*p| {
        if (p.entity != index) continue;
        for (p.model.hardpoints) |hp| if (std.ascii.eqlIgnoreCase(hp.name, mb.hardpoint)) {
            from = math.transformPoint(p.matrix, hp.position);
            break;
        };
        break;
    };
    // To the target's surface, on the line toward the beam's start.
    const centre = entityPosition(m, target);
    const tr = if (m.world.entities.items[target].object_type) |tt| tt.radius else 0;
    const dir_in = math.sub(from, centre);
    const din = @sqrt(math.dot(dir_in, dir_in));
    const to = if (din > tr and din > 1e-3) math.add(centre, math.scale(dir_in, tr / din)) else centre;
    const d = math.sub(to, from);
    const len = @sqrt(math.dot(d, d));
    if (len < 1) return true;
    // A frame in game coordinates with z along the beam (fromStorm3D),
    // each axis scaled.
    const zf: math.Vec3 = .{ d[0] / len, d[1] / len, -d[2] / len };
    const up0: math.Vec3 = if (@abs(zf[1]) > 0.95) .{ 1, 0, 0 } else .{ 0, 1, 0 };
    const xf = math.normalize(math.cross(up0, zf));
    const yf = math.cross(zf, xf);
    const rs = mb.radius_scale * model.scale;
    const ls = len / mb.length_scale;
    const fg: math.Vec3 = .{ from[0], from[1], -from[2] };
    const matrix = math.fromStorm3D(.{
        xf[0] * rs, xf[1] * rs, xf[2] * rs,
        yf[0] * rs, yf[1] * rs, yf[2] * rs,
        zf[0] * ls, zf[1] * ls, zf[2] * ls,
        fg[0],      fg[1],      fg[2],
    });
    var light = m.light;
    light.team = modelColour(m, e);
    light.time = state.anim_time;
    // Both passes: the beam models' materials may be opaque, blended or
    // additive.
    state.renderer.drawModel(gpu, view_proj, matrix, model.chain_matrices, light, .solid);
    state.renderer.drawModel(gpu, view_proj, matrix, model.chain_matrices, light, .additive);
    return true;
}

/// Where shot `s` is drawn: the sim moves it once a tick, so like the
/// crafts (smoothPosition) it is drawn between its last two places, a
/// step of speed x tick back along its way and where it is now.
pub fn shotPosition(m: *const MapState, s: sim.Shot) [3]f32 {
    if (s.aim == null) {
        // Back along its heading by the part of a tick not yet run.
        const back = (1 - m.alpha) * s.speed * sim.dt;
        return .{ s.position[0] - s.dir[0] * back, s.position[1] - s.dir[1] * back, s.position[2] - s.dir[2] * back };
    }
    const goal: [3]f32 = s.aim.?;
    var d: [3]f32 = undefined;
    for (0..3) |k| d[k] = goal[k] - s.position[k];
    const len = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
    if (len < 1e-3) return s.position;
    const back = (1 - m.alpha) * s.speed * sim.dt;
    var p: [3]f32 = undefined;
    for (0..3) |k| p[k] = s.position[k] - d[k] / len * back;
    return p;
}

pub fn drawCombat(m: *const MapState, view_proj: math.Mat4, view: math.Mat4) void {
    const now = @as(f32, @floatFromInt(m.world.tick)) + m.alpha;
    const eye = state.camera.eye();
    for (m.world.beams.items) |b| {
        const age = (now - @as(f32, @floatFromInt(b.tick))) * sim.dt;
        // Shown for the ordnance's lifeSpan (1.6 s for the stock phaser;
        // Beam::Simulate), following the target.
        const shown = b.duration;
        if (age > shown) continue;
        var to = entityPosition(m, b.target - 1);
        const from = muzzle(m, b.shooter - 1, b.mount, to);
        if (!b.hits) to[0] += 40;
        const shooter = &m.world.entities.items[b.shooter - 1];
        const weapons = shooter.weapons();
        var ord: ?sim.types.Ordnance = if (b.mount < weapons.len) weapons[b.mount].ordnance else null;
        if (ord) |o| if (o.flare_sprite.len > 0) {
            // Phaser::Init (0x57ecb0): a flare on the firing hardpoint
            // (NodeParticleEffect::AddParticle), Radius x
            // flareRadiusMultiplier across, for (1 - travelTimeFraction) x
            // lifeSpan seconds (10 s when that is over 5).
            const x = (1 - o.travel_time_fraction) * o.life_span;
            const lasts = if (x > 5) 10 else x;
            // In the owner's team colour with NORMAL_WEAPON_TEAM_COLOR,
            // else the shot's colour (Beam colour, Phaser +0xf0).
            var tint: [3]f32 = .{ 1, 1, 1 };
            if (state.weapon_team_colour) {
                tint = m.team_rgb[@intCast(std.math.clamp(shooter.team, 0, @as(i32, @intCast(m.team_rgb.len - 1))))];
            } else if (o.shot_colour) |ci| if (state.palette) |pal| {
                for (0..3) |k| tint[k] = @as(f32, @floatFromInt(pal[ci][k])) / 255;
            };
            if (age <= lasts) drawSpriteAtTint(o.flare_sprite, from, o.sprite_radius * o.flare_radius_multiplier, view_proj, 1, tint);
        };
        if (b.sprite.len > 0) ord = .{ .sprite = b.sprite, .sprite_radius = b.sprite_radius };
        if (ord) |o| if (spriteFrame(o.sprite, age, o.sprite_duration)) |st| {
            // Phaser::Submit (0x57edc0): ST3D_Sprite::RenderAsPolygon, a
            // camera-facing strip from muzzle to target `Radius` wide.
            const fade = 1 - age / shown;
            drawStrip(view_proj, eye, from, to, o.sprite_radius, st.tex, st.uv, .{ 1, 1, 1, if (b.hits) fade else fade * 0.5 });
            continue;
        };
        state.renderer.drawLines(if (b.hits) &state.beam_hit else &state.beam_miss, math.mul(view_proj, segment(from, to)));
    }
    // Borg colonising beams (ColonizingBeam::Simulate, Submit 0x576af0):
    // from the weapon's hardpoint to where the line to the planet's
    // centre meets its surface (its bounding sphere), as a strip
    // `Radius` wide, for the beam's lifeSpan.
    for (m.world.colony_beams.items) |b| {
        const si = m.world.getConst(b.ship) orelse continue;
        const pl = m.world.getConst(b.planet) orelse continue;
        const specials = si.specials();
        if (b.special >= specials.len) continue;
        const sp = specials[b.special];
        const age = (now - @as(f32, @floatFromInt(b.tick))) * sim.dt;
        const centre = entityPosition(m, b.planet - 1);
        const from = hardpointNear(m, b.ship - 1, sp.hardpoints, centre);
        const d = math.sub(centre, from);
        const len = @sqrt(math.dot(d, d));
        const pr = if (pl.object_type) |pt| pt.radius else 0;
        const to = if (len > pr and len > 1e-3) math.sub(centre, math.scale(d, pr / len)) else centre;
        if (spriteFrame(sp.sprite, age, sp.sprite_duration)) |st| {
            drawStrip(view_proj, eye, from, to, @max(sp.sprite_radius, 1), st.tex, st.uv, .{ 1, 1, 1, 1 });
        } else state.renderer.drawLines(&state.beam_hit, math.mul(view_proj, segment(from, to)));
    }
    // Mining beams: freighters to their moon while mining, orbital
    // processing facilities to the planet they extract from. Repair
    // ships' beams to what they repair.
    for (m.world.entities.items, 0..) |e, i| {
        if (!e.alive) continue;
        const target: u32 = if (e.mine_state == .mining and !e.mine_waiting) (e.moon orelse 0) else if (m.world.mending(&e)) |g| g else e.extracting;
        if (target == 0) continue;
        if (!drawMineBeam(m, view_proj, i, target - 1)) {
            state.renderer.drawLines(&state.mining_beam, math.mul(view_proj, segment(entityPosition(m, i), entityPosition(m, target - 1))));
        }
    }
    const right: math.Vec3 = .{ view[0], view[4], view[8] };
    const up: math.Vec3 = .{ view[1], view[5], view[9] };
    for (m.world.shots.items) |s| {
        const p = toRender(shotPosition(m, s));
        const o = s.ordnance;
        const age = @max(o.life_span - s.life, 0) + m.alpha * sim.dt;
        if (spriteFrame(o.sprite, age, o.sprite_duration)) |st| {
            if (o.length > 0) {
                // PulsePhaser::Submit (0x581cb0): a strip `Length` long
                // (shorter while still near the muzzle) behind the head,
                // `Radius` wide.
                const dir = math.normalize(math.sub(toRender(s.dir), .{ 0, 0, 0 }));
                const tail = math.sub(p, math.scale(dir, @min(o.length, age * s.speed)));
                drawStrip(view_proj, eye, tail, p, o.sprite_radius, st.tex, st.uv, .{ 1, 1, 1, 1 });
                continue;
            }
            // PhotonTorpedo::Submit (0x57f100): ST3D_Sprite::DrawScaled3D,
            // a camera-facing sprite `Radius` each way from the centre.
            const r = @max(o.sprite_radius, 0.5);
            const rx = math.scale(right, r);
            const uy = math.scale(up, r);
            state.renderer.drawQuad(view_proj, .{ math.sub(math.sub(p, rx), uy), math.sub(math.add(p, rx), uy), math.add(math.add(p, rx), uy), math.add(math.sub(p, rx), uy) }, st.tex, st.uv, .{ 1, 1, 1, 1 });
            continue;
        }
        const t = entityPosition(m, s.target - 1);
        const dir = math.normalize(math.sub(t, p));
        state.renderer.drawLines(&state.torpedo, math.mul(view_proj, segment(math.sub(p, math.scale(dir, 40)), p)));
    }
    // Effect ordnance in flight: its sprite, else a torpedo streak.
    for (m.world.special_shots.items) |s| {
        var sp_pos = s.position;
        if (m.world.getConst(s.target)) |te| {
            var d: [3]f32 = undefined;
            for (0..3) |k| d[k] = te.position[k] - s.position[k];
            const len = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
            if (len > 1e-3) for (0..3) |k| {
                sp_pos[k] -= d[k] / len * (1 - m.alpha) * s.speed * sim.dt;
            };
        }
        const p = toRender(sp_pos);
        if (spriteTexture(s.sprite)) |st| {
            const r = @max(s.sprite_radius * 2, 6);
            const rx = math.scale(right, r);
            const uy = math.scale(up, r);
            state.renderer.drawQuad(view_proj, .{ math.sub(math.sub(p, rx), uy), math.sub(math.add(p, rx), uy), math.add(math.add(p, rx), uy), math.add(math.sub(p, rx), uy) }, st.tex, st.uv, .{ 1, 1, 1, 1 });
            continue;
        }
        if (m.world.getConst(s.target)) |te| {
            const dir = math.normalize(math.sub(toRender(te.position), p));
            state.renderer.drawLines(&state.torpedo, math.mul(view_proj, segment(math.sub(p, math.scale(dir, 40)), p)));
        }
    }
    // Artillery shockwaves (ShockwaveExplosion::ConstructGeometry,
    // Simulate, AdjustLighting, Submit): a flat band of `rays` segments
    // from rate x age out to 2 x rate x age (the damage radius); the
    // texture runs across the band (inner edge v 0, outer v 1) and
    // alternates u 0/1 from ray to ray. Additive, in the explosion's
    // `color`; past fadeFactor x the end radius the colour falls off to
    // nothing at the end. (The game also scales the material colour by
    // that fraction every frame, so its fade is steeper; and it adds two
    // bands tilted +-2 units for a little thickness.)
    for (m.world.shockwaves.items) |wv| {
        if (wv.blast.texture.len == 0 or wv.age < 0.01) continue;
        const tex = state.renderer.textureEntry(state.io, &state.textures, wv.blast.texture);
        const inner = wv.blast.rate * wv.age;
        const outer = 2 * inner;
        const end = wv.blast.radius;
        if (outer <= 0 or outer >= end) continue;
        const ff = wv.blast.fade_factor;
        const fade: f32 = if (outer <= ff * end) 1 else std.math.clamp((end - outer) / @max((1 - ff) * end, 1e-3), 0, 1);
        const col = wv.blast.color;
        const tint: [4]f32 = .{ col[0] * fade, col[1] * fade, col[2] * fade, 1 };
        const c = wv.at;
        const n: usize = wv.blast.rays;
        for (0..n) |i| {
            const a0 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n)) * std.math.tau;
            const a1 = @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(n)) * std.math.tau;
            const d0: [2]f32 = .{ @cos(a0), @sin(a0) };
            const d1: [2]f32 = .{ @cos(a1), @sin(a1) };
            const ua: f32 = @floatFromInt(i % 2);
            const ub: f32 = @floatFromInt((i + 1) % n % 2);
            state.renderer.drawQuad(view_proj, .{
                toRender(.{ c[0] + d0[0] * outer, c[1], c[2] + d0[1] * outer }),
                toRender(.{ c[0] + d1[0] * outer, c[1], c[2] + d1[1] * outer }),
                toRender(.{ c[0] + d1[0] * inner, c[1], c[2] + d1[1] * inner }),
                toRender(.{ c[0] + d0[0] * inner, c[1], c[2] + d0[1] * inner }),
            }, tex, .{ ua, 0, ub, 1 }, tint);
        }
    }
}

pub fn makeSegment(color: [4]f32) render.Lines {
    const v = [_]render.LineVertex{ .{ .position = .{ 0, 0, 0 }, .color = color }, .{ .position = .{ 0, 0, 1 }, .color = color } };
    return render.Renderer.makeLines(&v);
}

/// Unit circle in the horizontal plane.
pub fn makeRing(c: [4]f32) !render.Lines {
    var v: std.ArrayList(render.LineVertex) = .empty;
    defer v.deinit(state.gpa);
    const n = 48;
    for (0..n) |i| {
        const a0 = @as(f32, @floatFromInt(i)) / n * std.math.tau;
        const a1 = @as(f32, @floatFromInt(i + 1)) / n * std.math.tau;
        try v.append(state.gpa, .{ .position = .{ @cos(a0), 0, @sin(a0) }, .color = c });
        try v.append(state.gpa, .{ .position = .{ @cos(a1), 0, @sin(a1) }, .color = c });
    }
    return render.Renderer.makeLines(v.items);
}

pub fn makeCross() !render.Lines {
    var v: std.ArrayList(render.LineVertex) = .empty;
    defer v.deinit(state.gpa);
    try render.renderer.appendCross(state.gpa, &v, .{ 0, 0, 0 }, 1, .{ 0.3, 1, 0.4, 0.9 });
    return render.Renderer.makeLines(v.items);
}
