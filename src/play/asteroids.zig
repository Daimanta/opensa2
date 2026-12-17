//! Asteroid fields: rocks moving about their field's centre.

const std = @import("std");
const armada = @import("armada");
const render = @import("render");
const math = armada.math;
const state = &@import("state.zig").state;
const MapState = @import("state.zig").MapState;
const ModelEntry = @import("state.zig").ModelEntry;
const cutsceneFade = @import("cutscene.zig").cutsceneFade;
const eyeOf = @import("cutscene.zig").eyeOf;
const modelFor = @import("models.zig").modelFor;
const shownToPlayer = @import("draw.zig").shownToPlayer;

/// AsteroidFieldClass (0x49c830): an asteroid field's ODF values.
pub const AsteroidFieldClass = struct {
    min: u8,
    max: u8,
    radius: f32,
    orbiting_speed: f32,
    repel: f32,
    rotation_speed: f32,
};

/// Room for the stock fields' maxAsteroids (8 at most).
pub const max_asteroids = 16;

/// The rock models a field picks from (AsteroidFieldClass's table at
/// 0x6b07e8, `master4` twice), scaled by the field's scaleSOD.
pub const asteroid_models = [_][]const u8{ "master", "master1", "master2", "master3", "master4", "master5", "master4", "master7" };

/// One rock (AsteroidInfo, 0x5c bytes): position, velocity and
/// acceleration in the field's frame, mass 1, spin (rad/s about its own
/// axes) and its turn so far.
pub const Asteroid = struct {
    model: *const ModelEntry,
    pos: math.Vec3,
    vel: math.Vec3 = .{ 0, 0, 0 },
    acc: math.Vec3 = .{ 0, 0, 0 },
    spin: [3]f32,
    rot: math.Mat4,
};

/// AsteroidField: the rocks of one field, moving under their pair forces
/// (Force 0x4a0cb0: (a/r^2 - 1/a) v^2 along the line between them,
/// pushing apart within a = repelIfWithin x fieldRadius, pulling beyond)
/// with the field's total energy kept (EnforceConservation 0x4a13e0).
/// Only the picture: the field's obstacle stays where the map puts it.
pub const AsteroidField = struct {
    entity: usize,
    frame: math.Mat4,
    scale: f32,
    rocks: [max_asteroids]Asteroid = undefined,
    n: usize = 0,
    /// repelIfWithin x fieldRadius, orbitingSpeed, and the rocks' room:
    /// (fieldRadius - largest rock)^2.
    a: f32,
    v: f32,
    limit: f32,
    /// The energy kept (+0x1cc).
    energy: f32 = 0,
};

/// U(-1, 1), as RandomSequence::GetFloat().
pub fn unitRandom(r: std.Random) f32 {
    return r.float(f32) * 2 - 1;
}

pub fn randomUnitVector(r: std.Random) math.Vec3 {
    while (true) {
        const v: math.Vec3 = .{ unitRandom(r), unitRandom(r), unitRandom(r) };
        const l = math.dot(v, v);
        if (l > 1e-4 and l <= 1) return math.scale(v, 1 / @sqrt(l));
    }
}

/// A random turn (BuildDirectionalMatrix of a random direction).
pub fn randomRotation(r: std.Random) math.Mat4 {
    const d = randomUnitVector(r);
    const yaw = std.math.atan2(d[0], d[2]);
    const pitch = std.math.asin(std.math.clamp(d[1], -1, 1));
    return math.mul(math.mul(math.rotationY(yaw), math.rotationX(-pitch)), math.rotationZ(r.float(f32) * std.math.tau));
}

/// AsteroidField::InitializeGeometry (0x49ffe0): minAsteroids..
/// maxAsteroids rocks of random models, at (R - largest) x (U, U/2, U)
/// in a random turn, moved so their centre of mass is the field's and
/// kept within the room; each sets off across its radius (|dir . r| <
/// 0.2) at twice orbitingSpeed, the field's net momentum taken out, and
/// spins at (U/2 + 0.4, 0.2, 0.7) x rotationSpeed. Seeded by the label,
/// so a map looks the same each time.
pub fn initAsteroidField(c: AsteroidFieldClass, scale: f32, frame: math.Mat4, entity: usize, label: []const u8) ?AsteroidField {
    var prng = std.Random.DefaultPrng.init(std.hash.Wyhash.hash(0x4a5f, label));
    const r = prng.random();
    var f: AsteroidField = .{ .entity = entity, .frame = frame, .scale = scale, .a = c.repel * c.radius, .v = c.orbiting_speed, .limit = 0 };
    f.n = c.min + r.uintAtMost(u8, c.max - c.min);
    var largest: f32 = 0;
    var k: usize = 0;
    while (k < f.n) : (k += 1) {
        const model = modelFor(asteroid_models[r.uintLessThan(usize, asteroid_models.len)]) orelse return null;
        if (model.gpu == null) return null;
        const size = (@sqrt(math.dot(model.bound_center, model.bound_center)) + model.bound_radius) * scale;
        largest = @max(largest, size);
        const room = @max(c.radius - largest, 1);
        const ra = unitRandom(r);
        const rb = unitRandom(r) * 0.5;
        const rc = unitRandom(r);
        f.rocks[k] = .{ .model = model, .pos = .{ room * rc, room * rb, room * ra }, .spin = undefined, .rot = randomRotation(r) };
    }
    const room = @max(c.radius - largest, 1);
    f.limit = room * room;
    recentreAsteroids(&f);
    var pot: f32 = 0;
    _ = asteroidEnergy(&f, &pot);
    var momentum: math.Vec3 = .{ 0, 0, 0 };
    for (f.rocks[0..f.n]) |*rock| {
        const l = @sqrt(math.dot(rock.pos, rock.pos));
        const u = if (l > 0) math.scale(rock.pos, 1 / l) else math.Vec3{ 1, 0, 0 };
        var dir = randomUnitVector(r);
        if (f.n > 1) while (@abs(math.dot(dir, u)) >= 0.2) {
            dir = randomUnitVector(r);
        };
        rock.vel = math.scale(dir, 2 * f.v);
        momentum = math.add(momentum, rock.vel);
        rock.spin = .{
            (unitRandom(r) * 0.5 + 0.4) * c.rotation_speed,
            (unitRandom(r) * 0.5 + 0.2) * c.rotation_speed,
            (unitRandom(r) * 0.5 + 0.7) * c.rotation_speed,
        };
    }
    const drift = math.scale(momentum, -1 / @as(f32, @floatFromInt(f.n)));
    var kinetic: f32 = 0;
    for (f.rocks[0..f.n]) |*rock| {
        rock.vel = math.add(rock.vel, drift);
        kinetic += 0.5 * math.dot(rock.vel, rock.vel);
    }
    f.energy = kinetic + pot;
    return f;
}

/// The centre of mass back to the field's centre, and every rock within
/// the room (|p|^2 at most limit - 1).
pub fn recentreAsteroids(f: *AsteroidField) void {
    var com: math.Vec3 = .{ 0, 0, 0 };
    for (f.rocks[0..f.n]) |rock| com = math.add(com, rock.pos);
    com = math.scale(com, 1 / @as(f32, @floatFromInt(f.n)));
    const most = f.limit - 1;
    for (f.rocks[0..f.n]) |*rock| {
        rock.pos = math.sub(rock.pos, com);
        const l2 = math.dot(rock.pos, rock.pos);
        if (l2 > most and most > 0) rock.pos = math.scale(rock.pos, @sqrt(most / l2));
    }
}

/// AsteroidField::GetStatistics (0x4a0e90): the total energy, and in
/// `pot` the pair potential (a/r + r/a) v^2 summed over pairs.
pub fn asteroidEnergy(f: *const AsteroidField, pot: *f32) f32 {
    var p: f32 = 0;
    var kinetic: f32 = 0;
    for (f.rocks[0..f.n], 0..) |rock, i| {
        kinetic += 0.5 * math.dot(rock.vel, rock.vel);
        for (f.rocks[i + 1 .. f.n]) |other| {
            const d = math.sub(rock.pos, other.pos);
            const r = @max(@sqrt(math.dot(d, d)), 1e-3);
            p += (f.a / r + r / f.a) * f.v * f.v;
        }
    }
    pot.* = p;
    return p + kinetic;
}

/// AsteroidField::InternalSimulate (0x4a1630): pair forces, then each
/// rock's velocity takes half the step's acceleration before it moves
/// and half after, and it turns by spin x dt about its own axes; then
/// EnforceConservation: recentred, and the speeds scaled so the energy
/// stays what it was (a change over 2% is taken as the new energy).
pub fn stepAsteroidField(f: *AsteroidField, dt: f32) void {
    if (f.n == 0 or dt <= 0) return;
    for (f.rocks[0..f.n]) |*rock| rock.acc = .{ 0, 0, 0 };
    for (f.rocks[0..f.n], 0..) |*rock, i| for (f.rocks[i + 1 .. f.n]) |*other| {
        const d = math.sub(rock.pos, other.pos);
        const r = @max(@sqrt(math.dot(d, d)), 1e-3);
        const force = math.scale(d, (f.a / (r * r) - 1 / f.a) * f.v * f.v / r);
        rock.acc = math.add(rock.acc, force);
        other.acc = math.sub(other.acc, force);
    };
    for (f.rocks[0..f.n]) |*rock| {
        rock.vel = math.add(rock.vel, math.scale(rock.acc, dt / 2));
        rock.pos = math.add(rock.pos, math.scale(rock.vel, dt));
        rock.vel = math.add(rock.vel, math.scale(rock.acc, dt / 2));
        const turn = math.mul(math.mul(math.rotationX(rock.spin[0] * dt), math.rotationY(rock.spin[1] * dt)), math.rotationZ(rock.spin[2] * dt));
        rock.rot = math.mul(rock.rot, turn);
    }
    recentreAsteroids(f);
    var pot: f32 = 0;
    const e = asteroidEnergy(f, &pot);
    if (@abs(e - f.energy) / @max(@abs(e + f.energy), 1e-6) > 0.02) {
        f.energy = e;
        return;
    }
    const kinetic = e - pot;
    const wanted = f.energy - pot;
    if (wanted < 0 or kinetic <= 1e-4) return;
    const k = @sqrt(wanted / kinetic);
    for (f.rocks[0..f.n]) |*rock| rock.vel = math.scale(rock.vel, k);
}

pub fn stepAsteroidFields(m: *MapState, dt: f32) void {
    // A long frame would throw close rocks apart.
    const step = @min(dt, 0.1);
    for (m.asteroid_fields) |*f| if (shownToPlayer(m, f.entity)) stepAsteroidField(f, step);
}

/// AsteroidField::Simulate (0x4a1980): each rock at its place in the
/// field's frame, turned and scaled (scaleSOD).
pub fn drawAsteroidFields(m: *const MapState, view_proj: math.Mat4, view: math.Mat4, phase: render.renderer.Phase) void {
    for (m.asteroid_fields) |*f| {
        const e = &m.world.entities.items[f.entity];
        if (e.hidden or !shownToPlayer(m, f.entity)) continue;
        if (cutsceneFade(m, f.entity, eyeOf(view)) <= 0) continue;
        for (f.rocks[0..f.n]) |*rock| {
            const local = math.mul(math.mul(math.translation(rock.pos), rock.rot), math.scaling(f.scale));
            state.renderer.drawModel(&rock.model.gpu.?, view_proj, math.mul(f.frame, local), rock.model.chain_matrices, m.light, phase);
        }
    }
}
