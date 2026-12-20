//! Colonising planets: colony ships, landing, colony pods and population.
//! World's methods for this live here; World (world.zig) names each, so
//! they are called as world.method() as before.

const std = @import("std");
const world = @import("world.zig");
const World = world.World;
const fmath = @import("fmath.zig");
const types = @import("types.zig");
const economy = @import("economy.zig");
const Entity = world.Entity;
const dt = world.dt;
const colony_aim_wait = World.colony_aim_wait;
const land_descent = World.land_descent;
const approach = World.approach;
const distance = World.distance;
const fire = World.fire;
const maxCrew = World.maxCrew;
const nearest = World.nearest;
const orbitAt = World.orbitAt;
const order = World.order;
const steer = World.steer;
const step = World.step;
const stop = World.stop;

/// Decommission: ships go to the nearest own shipyard or starbase and
/// are recycled there; stations are taken apart where they stand.
/// The most population planet `p` can hold (Planet::GetMaxPopulation:
/// its class's `maxPopulation` level).
pub fn maxPopulation(self: *const World, p: *const Entity) f32 {
    const t = p.object_type orelse return 0;
    return self.pop_levels[@min(t.civ_level, 4)];
}

/// The colonising special of `e` (its index), if it has one.
pub fn colonizeSpecial(e: *const Entity) ?usize {
    for (e.specials(), 0..) |sp, i| if (sp.kind == .colonize) return i;
    return null;
}

/// Whether `e` may start colonising `p` (Colony::CanStartColonizing,
/// Planet::IsColonizable): a colonizable planet that is nobody's or
/// the team's own and that no other colony ship is working.
pub fn canColonize(self: *const World, e: *const Entity, p: *const Entity) bool {
    if (!e.alive or !p.alive or colonizeSpecial(e) == null) return false;
    const pt = p.object_type orelse return false;
    if (pt.kind != .planet or !pt.colonizable) return false;
    if (p.colonized_by >= 0 and p.colonized_by != e.team) return false;
    const c = self.activeColonizer(p);
    return c == 0 or c == e.id;
}

/// The colony ship really colonising `p`: its `colonizer` if that ship
/// is still on the order (any other order cancels it,
/// CancelColonization), else 0.
pub fn activeColonizer(self: *const World, p: *const Entity) u32 {
    if (p.colonizer == 0) return 0;
    const c = self.getConst(p.colonizer) orelse return 0;
    if (!c.alive or c.duty != .colonize or c.duty_target != p.id) return 0;
    return p.colonizer;
}

/// Colonize (AiCommand 38; ColonyShipProcess::Handle_New_Command): a
/// colony ship takes a planet it may colonise. It will send up to the
/// sparse level's population in pods.
pub fn orderColonize(self: *World, id: u32, planet_id: u32) void {
    if (self.orderLocked(id)) return;
    const e = self.get(id) orelse return;
    const p = self.get(planet_id) orelse return;
    if (!self.canColonize(e, p)) return;
    self.startDuty(e, .colonize);
    e.duty_target = planet_id;
    e.colony_budget = self.pop_levels[1];
    e.colony_wait = colony_aim_wait;
    e.colony_circling = false;
}

/// Ends a colony ship's order and frees its planet.
pub fn endColonize(self: *World, e: *Entity) void {
    if (self.get(e.duty_target)) |p| if (p.colonizer == e.id) {
        p.colonizer = 0;
    };
    e.colony_budget = 0;
    e.colony_aiming = false;
    e.duty = .none;
    e.speed = 0;
    self.clearGoal(e);
}

/// ColonyShipProcess::mColonize (0x42ce50) for the pod ships: fly
/// until the planet is within the launcher's range (less 30), then
/// take the planet, face it, wait two seconds and fire pods. It ends
/// when the pods have carried the order's colonists, the planet is
/// full or the special energy is short; then the planet is the team's
/// and the ship hands it its crew above the red crew status.
pub fn updateColonize(self: *World, e: *Entity) void {
    const p = self.get(e.duty_target) orelse return self.endColonize(e);
    const index = colonizeSpecial(e) orelse return self.endColonize(e);
    const sp = e.specials()[index];
    const pt = p.object_type orelse return self.endColonize(e);
    if (!p.alive) return self.endColonize(e);
    const er = if (e.object_type) |t| t.radius else 0;
    var dx = e.position[0] - p.position[0];
    var dz = e.position[2] - p.position[2];
    const flat = @sqrt(dx * dx + dz * dz);
    // Measured flat: planets often sit above or below the ships'
    // plane, and the ship works round it at its own height.
    const gap = flat - er - pt.radius;
    const range = colonizeRange(sp);
    // Once circling, small drifts do not send it back to approach.
    const limit = if (e.colony_circling) range + 100 else range - 30;
    if (gap > limit) {
        e.colony_circling = false;
        e.colony_aiming = false;
        // A point beside the planet, range less 100 off its surface,
        // on the ship's side (Move_To_Formation, warp allowed).
        if (flat > 1e-3) {
            dx /= flat;
            dz /= flat;
        } else dz = 1;
        const r = er + pt.radius + @max(range - 100, 0);
        const spot: [3]f32 = .{ p.position[0] + dx * r, e.position[1], p.position[2] + dz * r };
        // The planet's square footprint is impassable on the path
        // grid (1.1 x its radius, so further out at the corners) and
        // the spot lies inside it: path there from afar, then steer
        // straight in.
        const footprint = pt.radius * 1.6 + er + range + 200;
        if (flat < footprint) {
            if (e.goal == null or distance(e.goal.?, spot) > 1) {
                self.clearGoal(e);
                e.goal = spot;
                e.target = spot;
            }
        } else {
            const edge = er + pt.radius * 1.6 + range + 100;
            const outside: [3]f32 = .{ p.position[0] + dx * edge, e.position[1], p.position[2] + dz * edge };
            if (e.goal == null or distance(e.goal.?, outside) > 50) self.setGoal(e, outside);
        }
        e.self_goal = true;
        return;
    }
    e.colony_circling = true;
    // Someone else's planet, or another ship at work on it: stop.
    const other = self.activeColonizer(p);
    if ((p.colonized_by >= 0 and p.colonized_by != e.team) or (other != 0 and other != e.id)) return self.endColonize(e);
    // ColonyShipProcess::mColonize: when the planet had no colonizer.
    if (other == 0) self.sayAt(.ColonizeStarted, e.team, e.position, 0);
    p.colonizer = e.id;
    // Circle_Static_Target: round the planet at the launcher's range
    // off its surface. The Borg (a beam, cBorgControl) hold, turn to lie
    // along the planet's normal and wait two seconds first.
    const beam = isColonyBeam(sp);
    if (!beam) {
        orbitAt(e, p.position, pt.radius + range, 1);
    } else {
        self.clearGoal(e);
        e.speed = 0;
        e.colony_aiming = true;
        if (!servoToNormal(e, p.position)) return;
        if (e.colony_wait > 0) {
            e.colony_wait -= dt;
            return;
        }
    }
    // Done when the planet is full, or when the budget is spent and
    // the last pods are down: the ship starts its descent with the
    // planet at the full sparse level, as in the game.
    const full = p.population >= self.maxPopulation(p) or (e.colony_budget <= 0 and !self.podsInFlight(e.id));
    if ((beam and e.special_energy < sp.cost) or full) return self.finishColonize(e, p, beam);
    if (e.colony_budget <= 0) return;
    if (e.special_cooldowns[index] > 0) return;
    e.special_energy -= sp.cost;
    e.special_cooldowns[index] = sp.cooldown;
    self.fired.append(self.gpa, .{ .shooter = e.id, .mount = 255 }) catch {};
    if (beam) {
        // FireColonizerPod with the beam: it carries its colonists down
        // over its transfer time (updateColonyBeams), taking them off
        // the budget as they land.
        const per = if (sp.value > 0 and sp.rate > 0) sp.rate / sp.value else dt;
        self.colony_beams.append(self.gpa, .{
            .ship = e.id,
            .planet = p.id,
            .team = e.team,
            .special = @intCast(@min(index, 255)),
            .per = per,
            .remaining = sp.value,
            .life = @max(sp.duration, sp.rate),
            .tick = self.tick,
        }) catch {};
        return;
    }
    // FireColonizerPod: a pod takes min(budget, partySize) colonists.
    const amount = @min(e.colony_budget, sp.value);
    e.colony_budget -= amount;
    if (sp.speed <= 0) {
        self.landColonists(p, e.team, amount);
    } else {
        self.pods.append(self.gpa, .{
            .ship = e.id,
            .planet = p.id,
            .team = e.team,
            .colonists = amount,
            .position = e.position,
            .speed = sp.speed,
            .model = sp.model,
            .trail_colour = sp.trail_colour,
            .trail_time = sp.trail_time,
        }) catch {};
    }
}

/// cBorgControl::BorgServoDirectionWithPitchOffset (0x4ac480) as
/// ColonyShipProcess::mColonize uses it: the ship turns to face away
/// from the planet's centre and pitches by a quarter turn, so that its
/// up axis lies along the planet's normal where it is. True once that
/// axis is within 0.98 (cosine) of the normal, the check mColonize
/// makes before it waits and fires.
pub fn servoToNormal(e: *Entity, centre: [3]f32) bool {
    const d: [3]f32 = .{ e.position[0] - centre[0], e.position[1] - centre[1], e.position[2] - centre[2] };
    const flat = @sqrt(d[0] * d[0] + d[2] * d[2]);
    const len = @sqrt(flat * flat + d[1] * d[1]);
    if (len < 1e-3) return true;
    // Yaw away from the planet (any, straight above or below it).
    if (flat > 1e-3) {
        const want_h = fmath.atan2(d[0], d[2]);
        var diff = want_h - e.heading;
        while (diff > std.math.pi) diff -= std.math.tau;
        while (diff < -std.math.pi) diff += std.math.tau;
        const turn = e.movement.turn_rate * dt;
        if (@abs(diff) <= turn) e.heading = want_h else e.heading += std.math.sign(diff) * turn;
    }
    // Pitch: the elevation of the normal less a quarter turn (the
    // original's +pi/2 offset; its pitch runs the other way to ours).
    const want_p = fmath.atan2(d[1], flat) - std.math.pi / 2.0;
    const m = e.movement;
    const rate = (if (m.pitch_omega > 0) m.pitch_omega else m.turn_rate) * (if (e.speed < 1) m.pitch_rest else 1);
    const step_p = @max(rate, 0.05) * dt;
    e.pitch += std.math.clamp(want_p - e.pitch, -step_p, step_p);
    // The ship's up axis (as drawn: front x right).
    const up = upAxis(e.heading, e.pitch);
    return (up[0] * d[0] + up[1] * d[1] + up[2] * d[2]) / len >= 0.98;
}

/// The up axis of a ship facing `heading` with its nose up by `pitch`
/// (the cross product of its front and right axes, as drawn).
pub fn upAxis(heading: f32, pitch: f32) [3]f32 {
    const sh = @sin(heading);
    const ch = @cos(heading);
    const sp = @sin(pitch);
    const cp = @cos(pitch);
    return .{ -sp * sh, cp, -sp * ch };
}

/// ColonizingBeam::Simulate (0x576b50): each beam lands its colonists
/// while its ship is still colonising that planet (else it goes at
/// once), whole colonists as their time comes, and goes when its
/// lifeSpan is over.
pub fn updateColonyBeams(self: *World) void {
    var i: usize = 0;
    while (i < self.colony_beams.items.len) {
        const b = &self.colony_beams.items[i];
        b.life -= dt;
        const p = self.get(b.planet);
        const working = p != null and p.?.alive and self.activeColonizer(p.?) == b.ship;
        if (!working) {
            _ = self.colony_beams.orderedRemove(i);
            continue;
        }
        b.accum += dt;
        var n = @floor(b.accum / b.per);
        b.accum -= n * b.per;
        n = @min(n, b.remaining);
        if (n > 0) {
            self.landColonists(p.?, b.team, n);
            b.remaining -= n;
            if (self.get(b.ship)) |s| s.colony_budget -= n;
        }
        if (b.life <= 0) {
            _ = self.colony_beams.orderedRemove(i);
            continue;
        }
        i += 1;
    }
}

/// Colony::GetColonizeRange (0x4af370): how far off the planet's
/// surface a colony ship works. For pods it is the pod ordnance's
/// `orbitRange` (ColonizerPodClass +0x168, read through the launcher's
/// ordnance class); a ship with a cleansing weapon (the Borg) uses 400.
pub fn colonizeRange(sp: types.Special) f32 {
    return if (isColonyBeam(sp)) 400 else sp.pod_orbit;
}

/// The Borg colonising beam (`colonybm`), as against pods.
pub fn isColonyBeam(sp: types.Special) bool {
    return std.ascii.eqlIgnoreCase(sp.effect_class, "colonybm");
}

/// The end of a colonise order (mColonize at 0x42d3e0): the planet is
/// the team's. A Borg ship hands it its crew above the red crew status
/// and stays; a pod ship gives it all its crew and lands on it.
pub fn finishColonize(self: *World, e: *Entity, p: *Entity, beam: bool) void {
    if (p.colonized_by != e.team) {
        p.colonized_by = e.team;
        self.say(.PlanetColonized, e);
        self.log.add(.planets_colonized, e.team, 1);
        self.log.colonised(self.gpa, e.team, self.tick);
        var n: f32 = 0;
        for (self.entities.items) |*o| if (o.alive and o.colonized_by == e.team) {
            n += 1;
        };
        self.log.add(.max_planets, e.team, n);
    }
    if (!beam) {
        p.crew += e.crew;
        if (p.colonizer == e.id) p.colonizer = 0;
        e.colony_budget = 0;
        const pr = if (p.object_type) |pt| pt.radius else 0;
        e.land_from = @max(distance(e.position, p.position) - pr, 1);
        e.duty = .land;
        return;
    }
    const keep = if (e.team >= 0 and e.team < economy.max_teams) self.race_crew[@intCast(e.team)].red * maxCrew(e) else 0;
    const moved = @max(@ceil(e.crew - keep), 0);
    e.crew -= moved;
    p.crew += moved;
    self.endColonize(e);
}

/// A pod colony ship flying down into its planet (ColonyShipProcess::
/// Do_Timestep with +0x1b0 set); gone once it reaches the surface.
pub fn updateLanding(self: *World, e: *Entity) void {
    const p = self.get(e.duty_target) orelse {
        e.duty = .none;
        return;
    };
    const pr = if (p.object_type) |pt| pt.radius else 0;
    const d = distance(e.position, p.position);
    if (d - pr <= 0 or d < 1e-3) {
        // Gone into the planet: the Admiral's Log neither loses nor
        // recycles it.
        self.log.landed(e.id);
        e.crew = 0;
        e.alive = false;
        e.recycled = true;
        e.speed = 0;
        e.duty = .none;
        return;
    }
    // Do_Timestep: keep circling, at the drawn scale's share of full
    // speed, on a circle `land_descent` x scale a second tighter
    // (the distance from the planet's centre shrinks; ships above or
    // below the planet sink toward it too).
    const scale = self.landingScale(e);
    const new_d = @max(d - land_descent * scale * dt, pr - 1);
    const off: [3]f32 = .{ e.position[0] - p.position[0], e.position[1] - p.position[1], e.position[2] - p.position[2] };
    const flat = @max(@sqrt(off[0] * off[0] + off[2] * off[2]), 1e-3);
    const speed = e.movement.max_speed * scale;
    const angle = fmath.atan2(off[0], off[2]) + speed / flat * dt;
    const k = new_d / d;
    const nflat = flat * k;
    e.position = .{ p.position[0] + fmath.sin(angle) * nflat, p.position[1] + off[1] * k, p.position[2] + fmath.cos(angle) * nflat };
    e.heading = angle + std.math.pi / 2.0;
    while (e.heading > std.math.pi) e.heading -= std.math.tau;
    e.speed = speed;
    e.target = null;
    e.goal = null;
}

/// Planet::Simulate (0x4b5220) for colonised planets:
/// - the planet's team gains crew: its race's `crewAccumulationRate`
///   x population / cfgPOP_HEAVY x 4 a second (Team::AddCrew);
/// - from the sparse level on, the population grows by
///   `crewAccumulationRate` x the planet's `civilianPopulationModifier`
///   x cfgPLANET_CIVILIAN_RATE_MODIFIER x (population / most x 4 + 1)
///   x 0.2 a second, up to the planet's most (its `maxPopulation`
///   level). Below sparse it does not grow.
/// - a colony with no colonists left is lost (Planet::NeutralizePlanet
///   0x4b5150): no crew, shields down, the owner hears ColonyLost
///   and loses a planet in the log.
pub fn updatePlanets(self: *World) void {
    const capacity = self.crewCapacity();
    for (self.entities.items) |*p| {
        if (!p.alive or p.colonized_by < 0 or p.colonized_by >= economy.max_teams) continue;
        const pt = p.object_type orelse continue;
        if (pt.kind != .planet) continue;
        if (p.crew <= 0) {
            self.say(.ColonyLost, p);
            self.log.add(.planets_lost, p.colonized_by, 1);
            p.crew = 0;
            p.shields = 0;
            p.colonized_by = -1;
            continue;
        }
        const team: usize = @intCast(p.colonized_by);
        const rate = self.crew_rate[team];
        const heavy = self.pop_levels[4];
        // Team::AddCrew stops at the team's crew capacity.
        if (heavy > 0) if (self.teamResources(p.colonized_by)) |r| {
            if (r.crew < capacity[team]) r.crew = @min(r.crew + rate * p.population / heavy * 4 * dt, capacity[team]);
        };
        if (p.population < self.pop_levels[1] or self.pop_levels[1] <= 0) continue;
        const most = self.maxPopulation(p);
        if (most <= 0) continue;
        const growth = rate * pt.civ_pop_modifier * self.civilian_rate * (p.population / most * 4 + 1) * 0.2;
        p.population = std.math.clamp(p.population + growth * dt, 0, @max(most, p.population));
    }
}

/// Whether pods fired by ship `id` are still on their way down.
pub fn podsInFlight(self: *const World, id: u32) bool {
    for (self.pods.items) |pod| if (pod.ship == id) return true;
    return false;
}

/// Colony pods: straight down to the planet's surface, then landing.
pub fn updatePods(self: *World) void {
    var i: usize = 0;
    while (i < self.pods.items.len) {
        const pod = &self.pods.items[i];
        const p = self.get(pod.planet) orelse {
            _ = self.pods.orderedRemove(i);
            continue;
        };
        const pr = if (p.object_type) |pt| pt.radius else 0;
        const d = distance(pod.position, p.position);
        const move = @max(pod.speed, 1) * dt;
        // At the surface (within this tick's step): land.
        if (d - pr <= move or d < 1e-3) {
            if (p.alive) self.landColonists(p, pod.team, pod.colonists);
            _ = self.pods.orderedRemove(i);
            continue;
        }
        const k = move / d;
        for (0..3) |j| pod.position[j] += (p.position[j] - pod.position[j]) * k;
        i += 1;
    }
}

/// How large a landing colony ship is drawn: from full size down to
/// 2/31 at the surface (the SetScaleEffect of Do_Timestep).
pub fn landingScale(self: *const World, e: *const Entity) f32 {
    if (e.duty != .land) return 1;
    const p = self.getConst(e.duty_target) orelse return 1;
    const pr = if (p.object_type) |pt| pt.radius else 0;
    const gap = @max(distance(e.position, p.position) - pr, 0);
    return @min((gap / @max(e.land_from, 1) * 15 + 1) * (2.0 / 31.0), 1);
}

/// Planet::LandColonists (0x4b57c0): colonists of `team` add to a
/// planet that is nobody's or that team's, up to its most.
pub fn landColonists(self: *World, p: *Entity, team: i32, amount: f32) void {
    if (p.colonized_by >= 0 and p.colonized_by != team) return;
    p.population = std.math.clamp(p.population + amount, 0, @max(self.maxPopulation(p), p.population));
}
