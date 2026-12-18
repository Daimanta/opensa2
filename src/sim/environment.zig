//! The map: visibility, nebulae, ion storms, black holes, subsystems.
//! World's methods for this live here; World (world.zig) names each, so
//! they are called as world.method() as before.

const std = @import("std");
const world = @import("world.zig");
const World = world.World;
const types = @import("types.zig");
const economy = @import("economy.zig");
const Entity = world.Entity;
const NebulaFx = world.NebulaFx;
const ObjectType = world.ObjectType;
const fmath = @import("fmath.zig");
const dt = world.dt;
const metaphasic_rate = world.metaphasic_rate;
const nebula_crew_loss = world.nebula_crew_loss;
const destroy = World.destroy;
const distance = World.distance;
const maxCrew = World.maxCrew;
const radiusOf = World.radiusOf;

/// Which nebula effects apply to a ship this tick, and their damage.
/// Which teams see what: a team sees its own objects and everything
/// within the sensor range (`rangeScan`, on the ground plane) of its
/// units; allies share what they see. Cloaked ships stay hidden from
/// other teams unless revealed.
pub fn updateVisibility(self: *World) void {
    const n = economy.max_teams;
    if (!self.fog) {
        for (self.entities.items) |*e| {
            e.seen = if (e.alive) std.math.maxInt(u16) else 0;
            e.seen_own = e.seen;
        }
        return;
    }
    for (self.entities.items) |*e| {
        e.seen = 0;
        if (e.alive and e.team >= 0 and e.team < n) e.seen = @as(u16, 1) << @intCast(e.team);
        if (e.alive) e.seen |= e.granted;
    }
    for (self.entities.items) |*s| {
        if (!s.alive or s.team <= 0 or s.team >= n) continue;
        if (s.object_type == null) continue;
        const r = self.scanRange(s);
        if (r <= 0) continue;
        // LineOfSightEffect: teams that see through this craft too.
        const bit = (@as(u16, 1) << @intCast(s.team)) | (if (s.sight_timer > 0) s.sight_teams else 0);
        for (self.entities.items) |*e| {
            if (!e.alive or e.seen & bit != 0) continue;
            if (e.team != s.team and !e.visible()) continue;
            const dx = e.position[0] - s.position[0];
            const dz = e.position[2] - s.position[2];
            if (dx * dx + dz * dz <= r * r) e.seen |= bit;
        }
    }
    // Allies share sight.
    for (self.entities.items) |*e| e.seen_own = e.seen;
    for (self.entities.items) |*e| {
        var shared = e.seen;
        for (0..n) |a| if (e.seen & (@as(u16, 1) << @intCast(a)) != 0) {
            for (0..n) |b| if (a != b and self.allied[a][b] and self.allied[b][a]) {
                shared |= @as(u16, 1) << @intCast(b);
            };
        };
        e.seen = shared;
    }
    if (self.dev.reveal) for (self.entities.items) |*e| if (e.alive) {
        e.seen |= 2;
        e.seen_own |= 2;
    };
}

/// Unlimited resources neither run out nor grow (Team::AddDilithium
/// 0x496e30 and the others return at once for such a team).
pub fn keepUnlimited(self: *World) void {
    for (self.unlimited, 0..) |u, t| if (u) {
        const officers = self.teams[t].officers;
        self.teams[t] = self.unlimited_amounts;
        self.teams[t].officers = officers;
    };
}

/// NebulaDeathImminent (NebulaClass::DamageAction 0x49e7b0): in a
/// crew-killing nebula when the crew is below the craft's
/// percentNebulaWarn (craft +0x1f0, from CraftClass +0x3e0), or in a
/// damaging one when both shields (Craft::GetShields: 0 without
/// shields) and hull are.
pub fn nebulaDeathWarning(self: *World, e: *const Entity, t: *const ObjectType, crew_killer: bool) void {
    if (e.team <= 0) return;
    const warn = t.percent_nebula_warn;
    const full = maxCrew(e);
    if (crew_killer and full > 0 and e.crew > 0 and e.crew / full < warn) return self.say(.NebulaDeathImminent, e);
    if (t.max_health <= 0) return;
    const full_shields = self.maxShields(e);
    const shields = if (full_shields > 0) e.shields / full_shields else 0;
    if (shields < warn and e.health / t.max_health < warn) self.say(.NebulaDeathImminent, e);
}

/// Nebula_Map::IsAffectedByDangerousNebulae for a point: inside a
/// nebula of type 1 or 2 (the ones that warn EnteringDangerousNebula),
/// or one that does damage or kills crew.
pub fn dangerousNebulaAt(self: *const World, at: [3]f32) bool {
    for (self.nebulae.items) |id| {
        const n = self.getConst(id) orelse continue;
        const nt = n.object_type orelse continue;
        const fx = nt.nebula orelse continue;
        if (distance(at, n.position) > nt.effect_radius) continue;
        if (fx.nebula_type == 1 or fx.nebula_type == 2 or fx.damage > 0 or fx.disable_crew) return true;
    }
    return false;
}

pub fn updateNebula(self: *World, e: *Entity) void {
    e.nebula = 0;
    e.nebula_speed_limit = -1;
    if (!e.movement.canMove()) return;
    const t = e.object_type orelse return;
    // NebulaClass::EffectAction (0x49e4d0) lowers the controller's
    // speed limit, which starts each frame at the craft's top speed.
    const impulse = self.impulseOf(e);
    var limit = @max(impulse, e.movement.warp_speed);
    var in_harm = false;
    for (self.nebulae.items) |id| {
        const n = self.get(id).?;
        const nt = n.object_type.?;
        if (distance(e.position, n.position) > nt.effect_radius) continue;
        const fx = nt.nebula.?;
        if (fx.max_speed_fraction > 0) {
            const v = impulse * fx.max_speed_fraction;
            if (v < limit and v >= 0) limit = v;
        } else if (fx.speed_limit >= 0 and fx.speed_limit < limit) limit = fx.speed_limit;
        if (fx.disable_weapons) e.nebula |= NebulaFx.weapons;
        if (fx.disable_shields) e.nebula |= NebulaFx.shields;
        if (fx.disable_sensors) e.nebula |= NebulaFx.sensors;
        if (fx.disable_crew) e.nebula |= NebulaFx.crew;
        if (fx.disable_cloak) e.nebula |= NebulaFx.cloak;
        if (fx.hide_contents) e.nebula |= NebulaFx.hidden;
        if (fx.nebula_type == 4) e.nebula |= NebulaFx.metaphasic;
        if (fx.damage > 0) self.applyDamage(e, fx.damage * dt, .{});
        if (fx.nebula_type == 1 or fx.nebula_type == 2) in_harm = true;
        if (fx.damage > 0 or fx.disable_crew) self.nebulaDeathWarning(e, t, fx.disable_crew);
    }
    // NebulaClass::DamageAction (0x49e7b0): EnteringDangerousNebula
    // once on entering a nebula of type 1 or 2 (the craft's flag
    // +0x223; opensa2 clears it on leaving).
    if (in_harm and !e.nebula_warned) self.say(.EnteringDangerousNebula, e);
    e.nebula_warned = in_harm;
    if (limit < @max(impulse, e.movement.warp_speed)) e.nebula_speed_limit = limit;
    if (e.nebula & NebulaFx.shields != 0) e.shields = 0;
    if (e.nebula & NebulaFx.crew != 0) e.crew = @max(e.crew - t.costs.crew * nebula_crew_loss / 100 * dt, 0);
    if (e.nebula & NebulaFx.metaphasic != 0) e.shields = @min(e.shields + t.max_health * metaphasic_rate / 100 * dt, t.max_health);
}

/// Shield recharge, subsystem repair, life support, special energy and
/// special weapon timers.
pub fn updateSystems(self: *World, e: *Entity) void {
    const t = e.object_type orelse return;
    if (!e.complete()) return;
    e.special_energy = @min(e.special_energy + t.special_energy_rate * dt, t.max_special_energy);
    for (&e.special_cooldowns) |*c| c.* = @max(c.* - dt, 0);
    e.held = @max(e.held - dt, 0);
    e.revealed = @max(e.revealed - dt, 0);
    if (e.granted_timer > 0) {
        e.granted_timer -= dt;
        if (e.granted_timer <= 0) e.granted = 0;
    }
    if (e.cloaked and e.nebula & NebulaFx.cloak != 0) e.cloaked = false;
    e.boost = @max(e.boost - dt, 0);
    if (e.destruct_timer > 0) {
        e.destruct_timer -= dt;
        if (e.destruct_timer <= 0) {
            self.selfDestruct(e);
            return;
        }
    }
    if (e.transport_shields_off > 0) {
        e.transport_shields_off = @max(e.transport_shields_off - dt, 0);
        e.shields = 0;
    } else if (e.shield_wait > 0) {
        e.shield_wait = @max(e.shield_wait - dt, 0);
    } else if (t.kind == .planet and !e.planet_shield) {
        e.shields = 0;
    } else if (!e.disabled(.shield_generator) and !e.crewless() and e.nebula & NebulaFx.shields == 0) {
        e.shields = @min(e.shields + t.shield_rate * dt, self.maxShields(e));
    }
    // Craft::mComputeModifiedRepairTime (0x4c8cf0): the system's repair
    // time x the crew status factor x the race's `repairStrength`, over
    // the hyper modifier.
    const strength: f32 = if (e.team >= 0 and e.team < economy.max_teams) self.race_crew[@intCast(e.team)].repair_strength else 1;
    for (&e.systems, t.subsystems, t.repair_times, 0..) |*sys, max, rt, k| {
        const repair_mod = if (e.hyper > 0) @max(e.hyper_mods[1], 0.01) else 1;
        if (sys.* < max and !e.crewless() and e.can_self_repair) sys.* = @min(sys.* + dt * repair_mod / (rt * self.crewMultiplier(e, .repair) * @max(strength, 0.01)), max);
        if (sys.* >= max) e.offline &= ~(@as(u8, 1) << @intCast(k));
    }
    if (e.disabled(.life_support)) e.crew = @max(e.crew - t.costs.crew * t.life_support_loss / 100 * dt, 0);
}

/// Ion storms (`IonStorm::EffectAction`): damageValue x the frame time
/// to every ship and station inside, friend or foe.
pub fn updateStorms(self: *World) void {
    var i: usize = 0;
    while (i < self.storms.items.len) {
        const st = &self.storms.items[i];
        if (st.delay > 0) {
            st.delay -= dt;
            i += 1;
            continue;
        }
        st.life -= dt;
        st.age += dt;
        if (st.life <= 0) {
            _ = self.storms.orderedRemove(i);
            continue;
        }
        const storm = st.*;
        for (self.entities.items) |*o| {
            if (!o.alive) continue;
            const t = o.object_type orelse continue;
            switch (t.kind) {
                .planet, .asteroid, .nebula, .wormhole, .black_hole, .background, .other => continue,
                else => {},
            }
            if (distance(o.position, storm.position) > storm.radius + radiusOf(o)) continue;
            self.applyDamage(o, storm.rate * dt, .{});
            // IonStorm::EffectAction: a station in the storm.
            if (o.object_type) |ot| if (types.isStation(ot.kind)) self.say(.BaseUnderAttack, o);
        }
        i += 1;
    }
}

/// Black holes (BlackHole::CheckGravityArea 0x4a3000): a craft within a
/// hole's GravityRadius has GravityForce x (GravityRadius / distance)^2
/// x dt added to its velocity, towards the centre, and the velocity is
/// then capped at its maximum speed; what crosses the EventRadius is
/// destroyed. Stations and other fixed objects are not moved.
///
/// The craft's flight control (cSmoothControl::mSimulate 0x4bcc10)
/// reads its speed back as the velocity along its nose, steers that
/// towards the speed it wants at its usual acceleration, rewrites the
/// velocity as nose x speed and moves the craft along its nose only. So
/// only the part of the pull along the craft's heading has any effect,
/// as a change of speed its engines then correct; the sideways part is
/// lost each frame. A craft is drawn in only when it points roughly at
/// or away from the hole and the pull along its heading beats its
/// engines.
pub fn updateBlackHoles(self: *World) void {
    for (self.entities.items) |*e| {
        if (!e.alive or !e.movement.canMove()) continue;
        var acc: [2]f32 = .{ 0, 0 };
        var caught = false;
        for (self.entities.items) |*h| {
            if (!h.alive or h.id == e.id) continue;
            const ht = h.object_type orelse continue;
            if (ht.kind != .black_hole or ht.gravity_radius <= 0) continue;
            const dx = h.position[0] - e.position[0];
            const dz = h.position[2] - e.position[2];
            const d = @sqrt(dx * dx + dz * dz);
            if (d > ht.gravity_radius) continue;
            if (d <= ht.event_radius or d < 1) {
                self.destroy(e);
                break;
            }
            caught = true;
            const k = ht.gravity_radius / d;
            const a = ht.gravity_force * k * k;
            acc[0] += dx / d * a;
            acc[1] += dz / d * a;
        }
        if (!e.alive or !caught) continue;
        const along = fmath.sin(e.heading) * acc[0] + fmath.cos(e.heading) * acc[1];
        const max_speed = e.movement.max_speed;
        e.speed = std.math.clamp(e.speed + along * dt, -max_speed, max_speed);
    }
}
