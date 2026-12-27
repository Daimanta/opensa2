//! Special weapons and their effects (drains, toggles, mines, temporal and
//! black hole effects). World's methods for this live here; World
//! (world.zig) names each, so they are called as world.method() as before.

const std = @import("std");
const world = @import("world.zig");
const World = world.World;
const types = @import("types.zig");
const economy = @import("economy.zig");
const ScanArea = @import("environment.zig").ScanArea;
const Entity = world.Entity;
const Hit = world.Hit;
const NebulaFx = world.NebulaFx;
const dt = world.dt;
const makeEntity = world.makeEntity;
const max_specials = world.max_specials;
const tick_rate = world.tick_rate;
const transporter_action_delay = world.transporter_action_delay;
const SpecialError = World.SpecialError;
const distance = World.distance;
const fire = World.fire;
const maxCrew = World.maxCrew;
const nearest = World.nearest;
const order = World.order;
const radiusOf = World.radiusOf;

/// Uses special weapon `index` of entity `id`, at `target_id` if it
/// needs one.
pub fn useSpecial(self: *World, id: u32, index: usize, target_id: ?u32) SpecialError!void {
    return self.useSpecialAt(id, index, target_id, null);
}

/// As `useSpecial`; location-aimed specials (`target_location`) also
/// take a point in space instead of a target.
pub fn useSpecialAt(self: *World, id: u32, index: usize, target_id: ?u32, point: ?[3]f32) SpecialError!void {
    const e = self.get(id) orelse return error.NoSuchSpecial;
    if (!e.alive or !e.complete() or e.crewless()) return error.NotReady;
    var buf: [max_specials]types.Special = undefined;
    const list = self.specialsOf(e, &buf);
    if (index >= list.len) return error.NoSuchSpecial;
    const sp = list[index];
    // Always-on specials are not fired (updateEffects applies them).
    if (sp.kind == .unsupported or types.isPassive(sp.kind)) return error.Unsupported;
    // Weapon::IsAvailable (0x66f050): the tech tree must allow the
    // weapon (a research pod for most special weapons).
    if (!self.specialAvailable(e, sp)) return error.NotReady;
    // The colonising launcher is an order on a planet: the ship flies
    // into range and fires its pods itself (AiCommand 38).
    if (sp.kind == .colonize) {
        const pid = target_id orelse return error.NeedsTarget;
        const p = self.get(pid) orelse return error.NeedsTarget;
        if (!self.canColonize(e, p)) return error.NeedsTarget;
        self.orderColonize(id, pid);
        return;
    }
    // SelfDestruct::Simulate (0x66cf80): using it again during the
    // countdown stops it (SelfDestructCancel).
    if (sp.kind == .self_destruct and e.destruct_timer > 0) {
        e.destruct_timer = 0;
        self.say(.SelfDestructCancel, e);
        return;
    }
    // A toggle that is on goes off at any time.
    if (sp.fx.effect == .toggle and index < 8 and e.toggles & (@as(u8, 1) << @intCast(index)) != 0) {
        _ = self.applySelfEffect(e, index, sp, null, null);
        return;
    }
    // Craft::FireAtSpecial: nothing fires during a cease fire.
    if (!self.cease_fire_over or e.paused > 0) return error.NotReady;
    if (e.special_cooldowns[index] > 0 or e.destruct_timer > 0) return error.NotReady;
    if (e.special_energy < sp.cost) return error.NoEnergy;
    var target: ?*Entity = null;
    var aim: ?[3]f32 = null;
    if (sp.target_location and point != null and target_id == null) {
        if (sp.range > 0 and distance(e.position, point.?) > sp.range) return error.OutOfRange;
        aim = point;
    } else if (sp.need_target) {
        const t = self.get(target_id orelse return error.NeedsTarget) orelse return error.NeedsTarget;
        if (!t.targetable() or t.id == e.id) return error.NeedsTarget;
        // Hull to hull, as for weapons.
        if (sp.range > 0 and distance(e.position, t.position) - radiusOf(e) - radiusOf(t) > sp.range) return error.OutOfRange;
        target = t;
        aim = t.position;
    } else if (target_id) |tid| {
        // Untargeted specials still know what the player pointed at
        // (centerEffectOnTarget).
        if (self.get(tid)) |t| if (t.targetable() and t.id != e.id) {
            target = t;
        };
    }
    e.special_energy -= sp.cost;
    e.special_cooldowns[index] = sp.cooldown;
    switch (sp.kind) {
        .damage => self.fire(e, target.?, sp.weapon, 255),
        .colonize => {},
        .hold => target.?.held = @max(target.?.held, if (sp.duration > 0) sp.duration else 10),
        .shield_disruptor => {
            const t = target.?;
            t.shields = 0;
            t.shield_wait = @max(t.shield_wait, if (sp.duration > 0) sp.duration else 10);
        },
        .self_destruct => {
            e.destruct_timer = @max(sp.duration, dt);
            e.destruct_radius = sp.value;
            self.say(.SelfDestructBegun, e);
        },
        .regeneration => if (e.object_type) |t| {
            e.health = @min(e.health + t.max_health * sp.value / 100, t.max_health);
        },
        .speed_boost => {
            e.boost = sp.duration;
            e.boost_factor = sp.value;
        },
        .cloak => {
            if (e.cloaked) {
                // Decloaking is free.
                e.special_energy += sp.cost;
                e.cloaked = false;
            } else if (e.nebula & NebulaFx.cloak != 0) {
                e.special_energy += sp.cost;
                return error.NotReady;
            } else {
                e.cloaked = true;
                e.attack = null;
                e.attack_ordered = false;
            }
        },
        .ion_storm => {
            const at = aim.?;
            const flight = if (sp.speed > 0) distance(e.position, at) / sp.speed else 0;
            self.storms.append(self.gpa, .{ .position = at, .radius = sp.value, .rate = sp.rate, .life = sp.duration, .delay = flight, .team = e.team, .odf = sp.leaves }) catch {};
        },
        .black_hole => {
            // BlackHoleCreator::Simulate, first frame: on the ship, or
            // on the target (not a planet) with centerEffectOnTarget;
            // the warning goes to everyone; the ship explodes.
            const bh = sp.black_hole;
            var at = e.position;
            if (bh.center_on_target) if (target) |t| {
                if (t.object_type == null or t.object_type.?.kind != .planet) at = t.position;
            };
            self.say(.BlackHoleCreatorWarning, e);
            self.black_holes.append(self.gpa, .{ .at = at, .scale = bh.initial_scale, .hold = bh.time_at_max, .spec = bh, .ordnance = sp.weapon.ordnance, .owner = e.id }) catch {};
            self.destroy(e);
        },
        .effect => {
            if (sp.area) |area| {
                // AreaEffectCannon/Missile::Simulate: every craft in
                // range (hull to hull) that the condition allows, not
                // the ship itself, up to maxTargets.
                if (sp.wave) |wv| self.shockwaves.append(self.gpa, .{ .at = e.position, .blast = wv, .owner = e.id }) catch {};
                var hit: i32 = 0;
                for (self.entities.items) |*o| {
                    if (!o.alive or o.id == e.id or o.crewless()) continue;
                    const ot = o.object_type orelse continue;
                    if (ot.kind != .ship and !types.isStation(ot.kind)) continue;
                    if (area.condition == 2 and self.alliedTeams(e.team, o.team)) continue;
                    if (area.condition == 1 and self.hostile(e, o)) continue;
                    if (distance(e.position, o.position) - radiusOf(e) - radiusOf(o) > area.range) continue;
                    if (area.max_targets > 0 and hit >= area.max_targets) break;
                    self.applyEffect(e, o, sp.fx);
                    hit += 1;
                }
            } else if (!self.applySelfEffect(e, index, sp, target, aim)) {
                if (target) |t| self.launchEffect(e, t, sp);
            }
        },
        .temporal => {
            // TemporalDisplacement::Hit (0x586e00), at once where it
            // is aimed: the warning to everyone, then a TimedPause of
            // lifeSpan on every craft (flag 0x8, not dying) within
            // `Radius` on the map plane that is not the owner or its
            // ally.
            const at = aim.?;
            self.sayAt(.TemporalDisplacementWarning, e.team, at, e.id);
            const r = sp.value;
            for (self.entities.items) |*o| {
                if (!o.alive or o.id == e.id) continue;
                const ot = o.object_type orelse continue;
                if (ot.kind != .ship and !types.isStation(ot.kind)) continue;
                if (self.alliedTeams(e.team, o.team)) continue;
                const dx = o.position[0] - at[0];
                const dz = o.position[2] - at[2];
                if (dx * dx + dz * dz > r * r) continue;
                o.paused = @max(o.paused, sp.duration);
                o.speed = 0;
            }
            self.temporals.append(self.gpa, .{ .at = at, .radius = r, .life = sp.duration, .model = sp.model }) catch {};
        },
        .unsupported, .detect_cloak => unreachable,
    }
}

/// Cloak detection (always on): cloaked ships of other teams within
/// the sensor range of `e` (its scan range, as for sight: on the ground
/// plane, with the team's sensor upgrade) are detected by its team. As
/// in the original: DetectCloak::Simulate (0x6695a0) flags the carrier's
/// scanner while the team has the technology, Cloak_Fog::Scan (0x494830)
/// marks what flagged scanners cover for their team, and
/// Scanner::Set_All_Entities_Visibility (0x493860) shows a cloaked ship
/// only to the teams marked there. Nothing reads the ODF's detectTimer.
pub fn detectCloaked(self: *World, e: *Entity) void {
    if (!e.alive or !e.complete() or e.crewless()) return;
    var buf: [max_specials]types.Special = undefined;
    for (self.specialsOf(e, &buf)) |sp| {
        if (sp.kind != .detect_cloak or !self.specialAvailable(e, sp)) continue;
        const r = self.scanRange(e);
        if (r <= 0 or e.team < 0 or e.team >= economy.max_teams) return;
        const area = ScanArea.init(self.bounds, e.position, r);
        for (self.entities.items) |*o| {
            if (!o.alive or !o.cloaked or o.team == e.team) continue;
            if (area.covers(o.position)) o.detected |= @as(u16, 1) << @intCast(e.team);
        }
        return;
    }
}

/// An effect ordnance's hit on `t` from `e` (the various Hit and
/// Simulate functions; see types.SpecialEffect). Effects that only
/// work on crafts leave planets alone (GameObject::IsPlanet).
pub fn applyEffect(self: *World, e: *Entity, t: *Entity, fx: types.EffectSpec) void {
    const tty = t.object_type orelse return;
    const planet = tty.kind == .planet;
    if (fx.art.len > 0 and !planet) {
        t.art = fx.art;
        t.art_timer = @max(t.art_timer, @max(fx.duration, 1));
    }
    switch (fx.effect) {
        .none => {},
        .disable => if (!planet) {
            self.timedDisable(t, fx.system, fx.duration);
            if (fx.force > 0 and t.movement.canMove()) {
                // Repulsion (RepulsionField::Hit 0x5820c0): its
                // velocity becomes repulsionForce straight away from
                // the ship.
                const dx = t.position[0] - e.position[0];
                const dz = t.position[2] - e.position[2];
                const len = @sqrt(dx * dx + dz * dz);
                if (len > 1e-3) t.push = .{ dx / len * fx.force, dz / len * fx.force };
            }
        },
        .disable_random => if (!planet) {
            // PoleronTorpedo::Hit: shields, engines, weapons, life
            // support or sensors.
            const systems = [_]u8{ 3, 2, 1, 5, 6 };
            const pick = systems[self.rng.random().uintLessThan(usize, systems.len)];
            self.timedDisable(t, pick, fx.duration);
        },
        .drain => if (!planet) self.drains.append(self.gpa, .{ .target = t.id, .from = fx.system, .rate = fx.rate, .timer = fx.duration }) catch {},
        .vampire => if (!planet) self.drains.append(self.gpa, .{ .target = t.id, .owner = e.id, .from = fx.system, .to = fx.system, .rate = fx.rate, .timer = fx.duration }) catch {},
        .convert => if (!planet) self.drains.append(self.gpa, .{ .target = t.id, .owner = e.id, .from = 9, .to = 8, .rate = fx.rate, .timer = fx.duration }) catch {},
        .invincible => t.invincible = @max(t.invincible, fx.duration),
        .hyper => {
            t.hyper = @max(t.hyper, fx.duration);
            t.hyper_mods = fx.mods;
        },
        .take_over => if (!planet and t.team != e.team) {
            // TimedChangeTeam: it joins the owner's team; its own
            // comes back when the time is up.
            if (t.taken_over <= 0) t.true_team = t.team;
            t.taken_over = @max(t.taken_over, fx.duration);
            t.team = e.team;
            t.attack = null;
            t.attack_ordered = false;
            self.leaveGroup(t);
        },
        .rabid => if (!planet) {
            t.rabid = @max(t.rabid, fx.duration);
            t.attack = null;
            t.attack_ordered = false;
        },
        .share_sight => if (e.team > 0 and e.team < economy.max_teams) {
            t.sight_teams |= @as(u16, 1) << @intCast(e.team);
            t.sight_timer = @max(t.sight_timer, fx.duration);
        },
        .crew_disrupt => if (!planet) {
            t.disrupted = @max(t.disrupted, fx.duration);
        },
        .repair => if (!planet) {
            // FedRepairTeam: every system back, and shieldsReturned x
            // full shields.
            t.systems = tty.subsystems;
            t.offline = 0;
            const full = self.maxShields(t);
            t.shields = @min(t.shields + full * fx.amount, full);
        },
        .add_shields => if (self.alliedTeams(e.team, t.team)) {
            const full = self.maxShields(t);
            t.shields = @min(t.shields + fx.amount, full);
        },
        .add_energy => if (self.alliedTeams(e.team, t.team)) {
            t.special_energy = @min(t.special_energy + fx.amount, tty.max_special_energy);
        },
        .kill_crew => if (!planet) {
            // PsychonicBlast: that share of the crew.
            t.crew = @max(t.crew - t.crew * fx.amount, 0);
        },
        .board => if (!planet and !self.alliedTeams(e.team, t.team)) {
            // KlingonCommandoTeam::Hit: a boarding party of Klingons.
            const strength = self.raceBoarding(e.team) * (if (e.object_type) |x| x.boarding_party_strength else 1);
            self.boarding.append(self.gpa, .{ .target = t.id, .team = e.team, .race = "klingon", .size = fx.amount, .strength = @max(strength, 0.01), .timer = transporter_action_delay }) catch {};
        },
        .planet_kill => if (planet) {
            // AccelCannon::Hit: civilians and colonists.
            t.population = @max(t.population - fx.amount, 0);
            t.crew = @max(t.crew - fx.rate, 0);
        },
        .dot => if (!planet) self.drains.append(self.gpa, .{ .target = t.id, .owner = e.id, .from = 10, .rate = fx.rate, .timer = fx.duration }) catch {},
        .scramble => if (!planet) {
            // Nanites::Hit: TimedScrambleInterface. On the human
            // player's craft the interface is scrambled; on a
            // computer player's its crew is disrupted (opensa2).
            if (t.team == 1) t.ui_scrambled = @max(t.ui_scrambled, fx.duration) else t.disrupted = @max(t.disrupted, fx.duration);
        },
        .disguise => if (!planet) {
            t.disguise = e.odf;
            t.disguise_timer = @max(t.disguise_timer, fx.duration);
        },
        .clone => if (!planet) {
            // ManheimEffect::CloneShip: a copy of it on the owner's
            // side for effectTimer.
            var n = makeEntity(tty, e.team, .{ t.position[0] + radiusOf(t) * 2 + 10, t.position[1], t.position[2] }, t.heading, "clone");
            n.expires = if (fx.duration > 0) fx.duration else 30;
            self.spawned.append(self.gpa, n) catch {};
        },
        .tech_assim => if (!planet) {
            // TechAssimBeam::Simulate (GetAssimilatableWeapon,
            // Carrier::AddExtraWeapon): the target's first special
            // weapon marked `assimilatable` (opensa2: its first that
            // works and is not a colony pod) becomes the owner's.
            if (e.object_type) |et| if (et.specials.len < max_specials) {
                for (tty.specials, 0..) |tsp, k| {
                    if (k >= 255 or tsp.kind == .unsupported or tsp.kind == .colonize) continue;
                    if (tsp.fx.effect == .tech_assim) continue;
                    e.extra_odf = t.odf;
                    e.extra_index = @intCast(k);
                    break;
                }
            };
        },
        .toggle, .teleport, .mass_teleport, .summon, .separate, .fuse, .make_nebula, .nebula_flux, .mine => {},
    }
}

/// TimedDisable (0x60eb80): SYSTEM_TYPE 1 weapons, 2 engines, 3
/// shields (and they drop), 4 shields, 5 life support, 6 sensors.
pub fn timedDisable(self: *World, t: *Entity, system: u8, seconds: f32) void {
    _ = self;
    const s: types.Subsystem = switch (system) {
        1 => .weapons,
        2 => .engines,
        3, 4 => .shield_generator,
        5 => .life_support,
        6 => .sensors,
        else => return,
    };
    const k = @backingInt(s);
    t.timed_off[k] = @max(t.timed_off[k], seconds);
    if (system == 3) t.shields = 0;
    if (s == .engines) t.speed = 0;
}

/// The special weapon effects' clocks.
pub fn updateEffects(self: *World, e: *Entity) void {
    for (&e.timed_off) |*x| x.* = @max(x.* - dt, 0);
    e.invincible = @max(e.invincible - dt, 0);
    e.hyper = @max(e.hyper - dt, 0);
    e.rabid = @max(e.rabid - dt, 0);
    e.disrupted = @max(e.disrupted - dt, 0);
    e.scramble_timer = @max(e.scramble_timer - dt, 0);
    e.cloak_fire = @max(e.cloak_fire - dt, 0);
    if (e.art_timer > 0) {
        e.art_timer -= dt;
        if (e.art_timer <= 0) e.art = "";
    }
    e.enhance_timer = @max(e.enhance_timer - dt, 0);
    e.slow_timer = @max(e.slow_timer - dt, 0);
    if (e.disguise_timer > 0) {
        e.disguise_timer -= dt;
        if (e.disguise_timer <= 0) e.disguise = "";
    }
    if (e.expires > 0) {
        e.expires -= dt;
        if (e.expires <= 0) {
            e.expires = 0;
            self.destroy(e);
            return;
        }
    }
    if (e.toggles != 0) self.updateToggles(e);
    if (e.push[0] != 0 or e.push[1] != 0) {
        e.position[0] += e.push[0] * dt;
        e.position[2] += e.push[1] * dt;
        const damp = std.math.pow(f32, 0.5, dt);
        e.push = .{ e.push[0] * damp, e.push[1] * damp };
        if (@abs(e.push[0]) + @abs(e.push[1]) < 1) e.push = .{ 0, 0 };
        self.keepOnMap(e);
    }
    e.ui_scrambled = @max(e.ui_scrambled - dt, 0);
    // PhaseCloakDevice: energyDrainRate a second while cloaked.
    if (e.cloaked) for (e.specials()) |sp| if (sp.kind == .cloak and sp.drain > 0) {
        e.special_energy -= sp.drain * dt;
        if (e.special_energy <= 0) {
            e.special_energy = 0;
            e.cloaked = false;
        }
    };
    if (e.sight_timer > 0) {
        e.sight_timer -= dt;
        if (e.sight_timer <= 0) e.sight_teams = 0;
    }
    if (e.taken_over > 0) {
        e.taken_over -= dt;
        if (e.taken_over <= 0) {
            e.team = e.true_team;
            e.attack = null;
            e.attack_ordered = false;
            self.leaveGroup(e);
        }
    }
}

/// Drains (TimedDrain 0x60eee0, VampireEffect, ConvertEffect).
pub fn updateDrains(self: *World) void {
    var i: usize = 0;
    while (i < self.drains.items.len) {
        const d = &self.drains.items[i];
        d.timer -= dt;
        const t = self.get(d.target);
        if (d.timer <= 0 or t == null or !t.?.alive) {
            _ = self.drains.orderedRemove(i);
            continue;
        }
        const drain = d.*;
        const tgt = t.?;
        const want = drain.rate * dt;
        var took: f32 = 0;
        switch (drain.from) {
            7 => {
                took = @min(want, tgt.crew);
                tgt.crew -= took;
            },
            8 => {
                took = @min(want, tgt.shields);
                tgt.shields -= took;
            },
            9 => {
                took = @min(want, tgt.special_energy);
                tgt.special_energy -= took;
            },
            // Damage over time (TimedDamageEffect).
            10 => {
                self.hit_by = drain.owner;
                self.applyDamage(tgt, want, .{});
                self.hit_by = null;
            },
            else => {},
        }
        if (drain.owner != 0) if (self.get(drain.owner)) |o| if (o.alive) {
            switch (drain.to) {
                7 => o.crew = @min(o.crew + took, maxCrew(o)),
                8 => {
                    const full = self.maxShields(o);
                    o.shields = @min(o.shields + took, full);
                },
                else => {},
            }
        };
        i += 1;
    }
}

/// Effects that work on the ship itself or at a point rather than on
/// the craft hit; false when `sp` is not one of them.
pub fn applySelfEffect(self: *World, e: *Entity, index: usize, sp: types.Special, target: ?*Entity, aim: ?[3]f32) bool {
    const fx = sp.fx;
    switch (fx.effect) {
        .toggle => {
            // A toggle weapon: on (paid), or off again.
            const bit = @as(u8, 1) << @intCast(@min(index, 7));
            if (e.toggles & bit != 0) {
                e.toggles &= ~bit;
            } else {
                // Paid while on (updateToggles), not up front.
                e.special_energy += sp.cost;
                e.toggles |= bit;
                e.toggle_clock = 0;
            }
        },
        .disguise => {
            // HoloGenWeapon on the ship: it looks like the target's
            // class. (The holo emitter, an area weapon, disguises
            // others as the owner's class in applyEffect.)
            const t = target orelse return true;
            e.disguise = t.odf;
            e.disguise_timer = @max(fx.duration, sp.weapon.ordnance.life_span);
        },
        .teleport => {
            const at = aim orelse return true;
            e.position = .{ at[0], e.position[1], at[2] };
            self.clearGoal(e);
            e.speed = 0;
            self.keepOnMap(e);
        },
        .mass_teleport => {
            // WormholeGenerator: the ship and allied ships near it
            // come out at the point, keeping their places.
            const at = aim orelse return true;
            const from = e.position;
            for (self.entities.items) |*o| {
                if (!o.alive or !o.movement.canMove() or !self.alliedTeams(e.team, o.team)) continue;
                if (distance(o.position, from) > fx.radius) continue;
                o.position[0] = at[0] + (o.position[0] - from[0]);
                o.position[2] = at[2] + (o.position[2] - from[2]);
                self.clearGoal(o);
                o.speed = 0;
                self.keepOnMap(o);
            }
        },
        .summon => {
            const table = self.table orelse return true;
            const st = table.get(fx.name) catch return true;
            if (st.missing) return true;
            const r = radiusOf(e) + st.radius + 50;
            const n = makeEntity(st, e.team, .{ e.position[0] + r, e.position[1], e.position[2] }, e.heading, "summoned");
            self.spawned.append(self.gpa, n) catch {};
        },
        .separate => {
            // SeparatingWeapon::Simulate: the saucer and the battle
            // bridge take its place, sharing its hull fraction.
            const table = self.table orelse return true;
            const t = e.object_type orelse return true;
            const frac = if (t.max_health > 0) e.health / t.max_health else 1;
            for ([_][]const u8{ fx.name, fx.name2 }, 0..) |name, k| {
                const st = table.get(name) catch continue;
                if (st.missing) continue;
                const side: f32 = if (k == 0) 1 else -1;
                var n = makeEntity(st, e.team, .{ e.position[0] + side * (st.radius + 10), e.position[1], e.position[2] }, e.heading, "separated");
                n.health = st.max_health * frac;
                self.spawned.append(self.gpa, n) catch {};
            }
            self.destroy(e);
        },
        .fuse => {
            // FusingWeapon: with the nearest ally of its class.
            const table = self.table orelse return true;
            const st = table.get(fx.name) catch return true;
            if (st.missing) return true;
            var best: ?*Entity = null;
            var best_d: f32 = fx.radius;
            for (self.entities.items) |*o| {
                if (!o.alive or o.id == e.id or o.team != e.team or !std.ascii.eqlIgnoreCase(o.odf, e.odf)) continue;
                const d = distance(o.position, e.position);
                if (d <= best_d) {
                    best = o;
                    best_d = d;
                }
            }
            const other = best orelse {
                e.special_energy += sp.cost;
                return true;
            };
            if (self.teamResources(e.team)) |r| {
                if (r.metal < fx.amount) {
                    e.special_energy += sp.cost;
                    return true;
                }
                r.metal -= fx.amount;
            }
            var mid: [3]f32 = undefined;
            for (0..3) |k| mid[k] = (e.position[k] + other.position[k]) / 2;
            self.spawned.append(self.gpa, makeEntity(st, e.team, mid, e.heading, "fused")) catch {};
            self.destroy(other);
            self.destroy(e);
        },
        .make_nebula => {
            const at = aim orelse return true;
            const table = self.table orelse return true;
            const st = table.get(fx.name) catch return true;
            if (st.missing) return true;
            if (st.kind == .nebula) {
                var n = makeEntity(st, 0, at, 0, "made nebula");
                n.expires = if (fx.duration > 0) fx.duration else 60;
                self.spawned.append(self.gpa, n) catch {};
            } else {
                // An Utritium ball: a damaging cloud (UtritiumBall
                // damageValue a second within its Radius for its
                // lifeTimer), as an ion storm.
                self.storms.append(self.gpa, .{ .position = at, .radius = if (st.radius > 0) st.radius else fx.radius, .rate = st.utritium_damage, .life = st.utritium_life, .team = e.team, .odf = fx.name }) catch {};
            }
        },
        .nebula_flux => {
            // NebulaFlux::Hit: crafts inside a nebula near the point.
            const at = aim orelse return true;
            for (self.entities.items) |*o| {
                if (!o.alive or o.nebula == 0) continue;
                const ot = o.object_type orelse continue;
                if (ot.kind != .ship and !types.isStation(ot.kind)) continue;
                if (distance(o.position, at) > fx.radius) continue;
                self.hit_by = e.id;
                self.applyDamage(o, fx.amount, sp.weapon.ordnance);
                self.hit_by = null;
            }
        },
        .mine => self.mines.append(self.gpa, .{ .at = e.position, .team = e.team, .radius = fx.radius, .slow = fx.amount, .life = if (fx.duration > 0) fx.duration else 300 }) catch {},
        else => return false,
    }
    return true;
}

/// The specials of `e`: its class's, then an assimilated one.
pub fn specialsOf(self: *const World, e: *const Entity, buf: *[max_specials]types.Special) []const types.Special {
    const own = e.specials();
    @memcpy(buf[0..own.len], own);
    var n = own.len;
    if (e.extra_odf.len > 0 and n < max_specials) if (self.table) |table| {
        if (table.map.get(e.extra_odf)) |xt| if (e.extra_index < xt.specials.len) {
            buf[n] = xt.specials[e.extra_index];
            n += 1;
        };
    };
    return buf[0..n];
}

pub fn shieldFraction(e: *const Entity) f32 {
    const t = e.object_type orelse return 0;
    // (Without the team's upgrade: a fraction of the class's shields.)
    const full = if (e.max_shields > 0) e.max_shields else t.max_health;
    return if (full > 0) e.shields / full else 0;
}

/// The computer's use of the effect specials that are not plain
/// attacks, after their classes' CombatUtility (a use when it is
/// above 0). True when `sp` is one of them.
pub fn aiEffectUse(self: *World, e: *Entity, i: usize, sp: types.Special, hurt: bool) bool {
    _ = hurt;
    const fx = sp.fx;
    const under_attack = self.tick - e.last_hit_tick <= tick_rate;
    const in_combat = e.attack != null;
    const on = i < 8 and e.toggles & (@as(u8, 1) << @intCast(i)) != 0;
    switch (fx.effect) {
        .toggle => {
            // ReflectWeaponClass: on when under attack and low;
            // PointDefenseLaserClass: under attack; the affectors and
            // the flux wave: while fighting. Off again when the need
            // is over.
            const want = switch (fx.toggle) {
                .reflect => under_attack and shieldFraction(e) < 0.3,
                .point_defense => under_attack,
                .sensor_scramble, .weapon_enhance, .flux_wave => in_combat,
                .cloak_enhance => in_combat,
                .none => false,
            };
            // Only for computer players: the human player's toggles
            // are theirs to switch.
            const ai_team = e.team > 0 and e.team < economy.max_teams and self.ai[@intCast(e.team)] != null;
            if (ai_team and want != on and (on or e.special_energy >= sp.cost * 2)) self.useSpecial(e.id, i, null) catch {};
        },
        // ShieldRemodulationClass: shields below half and under
        // attack, on itself.
        .invincible => if (under_attack and shieldFraction(e) < 0.5) {
            self.useSpecial(e.id, i, e.id) catch {};
        },
        // DeathChantClass: fighting and not already hyper.
        .hyper => if (in_combat and e.hyper <= 0) {
            self.useSpecial(e.id, i, null) catch {};
        },
        // FedRepairTeam, FedShieldEmitter, BorgEnergyEmitter: an ally
        // (or itself) that needs it.
        .repair, .add_shields, .add_energy => {
            var best: ?u32 = null;
            for (self.entities.items) |*o| {
                if (!o.alive or !self.alliedTeams(e.team, o.team)) continue;
                const ot = o.object_type orelse continue;
                if (ot.kind != .ship and !types.isStation(ot.kind)) continue;
                const reach = if (sp.area) |a| a.range else sp.range;
                if (distance(o.position, e.position) - radiusOf(o) - radiusOf(e) > reach) continue;
                const needs = switch (fx.effect) {
                    .repair => o.offline != 0 or shieldFraction(o) < 0.5,
                    .add_shields => shieldFraction(o) < 0.5,
                    else => ot.max_special_energy > 0 and o.special_energy < ot.max_special_energy * 0.5 and o.id != e.id,
                };
                if (needs) {
                    best = o.id;
                    break;
                }
            }
            if (best) |b| self.useSpecial(e.id, i, if (sp.area != null) null else b) catch {};
        },
        // SeparatingWeaponClass (-1), FusingWeaponClass,
        // TransientRiftClass, BioPulseClass (0): never by the AI.
        .separate, .fuse, .teleport => {},
        // WormholeGeneratorClass: to the largest enemy base it knows.
        .mass_teleport => if (in_combat or e.attack == null) {
            var best: ?[3]f32 = null;
            var best_hp: f32 = 0;
            for (self.entities.items) |*o| {
                if (!o.alive or !self.hostile(e, o) or !o.visibleTo(e.team)) continue;
                const ot = o.object_type orelse continue;
                if (!types.isStation(ot.kind) or ot.max_health <= best_hp) continue;
                best = o.position;
                best_hp = ot.max_health;
            }
            if (best) |at| if (distance(at, e.position) > 3000) {
                self.useSpecialAt(e.id, i, null, at) catch {};
            };
        },
        // QuantumEffectClass, GravityMineClass, HoloEmitterClass,
        // ClairvoyanceClass: while fighting.
        .summon, .mine, .share_sight => if (in_combat) {
            if (sp.need_target) {
                if (e.attack) |tid| self.useSpecial(e.id, i, tid) catch {};
            } else self.useSpecial(e.id, i, null) catch {};
        },
        // HoloGenWeaponClass, ManheimEffectClass (target shields
        // down), UtritiumBeamClass, NebulaCreatorClass: at the
        // current enemy target.
        .disguise, .clone, .make_nebula => if (e.attack) |tid| if (self.get(tid)) |te| if (self.hostile(e, te)) {
            if (fx.effect == .clone and te.shields >= 1) return true;
            if (sp.area != null) {
                self.useSpecial(e.id, i, null) catch {};
            } else if (sp.target_location) {
                self.useSpecialAt(e.id, i, null, te.position) catch {};
            } else self.useSpecial(e.id, i, tid) catch {};
        },
        // DronesClass, NanitesClass, TechAssim*Class, NebulaFlux,
        // bio pulse (never): at the current enemy target.
        .dot, .scramble, .tech_assim, .nebula_flux => if (e.attack) |tid| if (self.get(tid)) |te| if (self.hostile(e, te)) {
            if (sp.effect_class.len > 0 and std.ascii.eqlIgnoreCase(sp.effect_class, "biopulse")) return true;
            if (fx.effect == .nebula_flux) {
                if (te.nebula != 0) self.useSpecialAt(e.id, i, null, te.position) catch {};
            } else self.useSpecial(e.id, i, tid) catch {};
        },
        else => return false,
    }
    return true;
}

/// An effect ordnance at `t`: torpedoes and missiles (a `shotSpeed`
/// below 5000) fly there first, beams and the rest land at once.
pub fn launchEffect(self: *World, e: *Entity, t: *Entity, sp: types.Special) void {
    if (sp.speed > 0 and sp.speed < 5000) {
        const flight = distance(e.position, t.position) / sp.speed;
        self.special_shots.append(self.gpa, .{ .owner = e.id, .target = t.id, .position = e.position, .speed = sp.speed, .life = @max(sp.weapon.ordnance.life_span, flight + 1), .fx = sp.fx, .sprite = sp.weapon.ordnance.sprite, .sprite_radius = sp.weapon.ordnance.sprite_radius }) catch {};
        return;
    }
    // Beams show for their lifeSpan (at most 3 s).
    if (sp.weapon.ordnance.sprite.len > 0) self.beams.append(self.gpa, .{ .shooter = e.id, .target = t.id, .mount = 255, .hits = true, .tick = self.tick, .duration = std.math.clamp(sp.weapon.ordnance.life_span, 0.5, 3), .sprite = sp.weapon.ordnance.sprite, .sprite_radius = sp.weapon.ordnance.sprite_radius }) catch {};
    self.applyEffect(e, t, sp.fx);
}

pub fn updateSpecialShots(self: *World) void {
    var i: usize = 0;
    while (i < self.special_shots.items.len) {
        const s = &self.special_shots.items[i];
        s.life -= dt;
        const t = self.get(s.target);
        if (s.life <= 0 or t == null or !t.?.alive) {
            _ = self.special_shots.orderedRemove(i);
            continue;
        }
        const step_len = s.speed * dt;
        const d = distance(s.position, t.?.position);
        if (d <= step_len + radiusOf(t.?)) {
            const shot = s.*;
            _ = self.special_shots.orderedRemove(i);
            if (self.get(shot.owner)) |o| self.applyEffect(o, self.get(shot.target).?, shot.fx);
            continue;
        }
        for (0..3) |k| s.position[k] += (t.?.position[k] - s.position[k]) / d * step_len;
        i += 1;
    }
}

/// The reflect toggle that is on for `t`, if any.
pub fn reflectOf(self: *const World, t: *const Entity) ?types.EffectSpec {
    _ = self;
    if (t.toggles == 0) return null;
    for (t.specials(), 0..) |sp, i| {
        if (i >= 8 or t.toggles & (@as(u8, 1) << @intCast(i)) == 0) continue;
        if (sp.fx.toggle == .reflect) return sp.fx;
    }
    return null;
}

/// Toggles that are on: their pulses (RangedObjectAffector every
/// timeBetween on allied crafts in range; point defense; flux wave).
pub fn updateToggles(self: *World, e: *Entity) void {
    e.toggle_clock -= dt;
    const pulse = e.toggle_clock <= 0;
    var buf: [max_specials]types.Special = undefined;
    for (self.specialsOf(e, &buf), 0..) |sp, i| {
        if (i >= 8 or e.toggles & (@as(u8, 1) << @intCast(i)) == 0) continue;
        const fx = sp.fx;
        // Toggles use their specialEnergyCost a second while on (the
        // flux wave pays per wave instead) and go off when it runs
        // out.
        if (fx.toggle != .flux_wave) {
            e.special_energy -= sp.cost * dt;
            if (e.special_energy <= 0) {
                e.special_energy = 0;
                e.toggles &= ~(@as(u8, 1) << @intCast(i));
                continue;
            }
        }
        switch (fx.toggle) {
            .none, .reflect => {},
            // CloakEnhancer::AffectAlliedCraft (0x662c30): a cloaked
            // ally may fire while cloaked for 0.5 s (craft +0x240,
            // read by Craft::FireAtRegular).
            .cloak_enhance => if (pulse) {
                e.toggle_clock = fx.period;
                if (sp.wave) |wv| self.shockwaves.append(self.gpa, .{ .at = e.position, .blast = wv, .owner = e.id }) catch {};
                for (self.entities.items) |*o| {
                    if (!o.alive or !o.cloaked or !self.alliedTeams(e.team, o.team)) continue;
                    if (distance(o.position, e.position) - radiusOf(e) - radiusOf(o) > fx.radius) continue;
                    o.cloak_fire = 0.5;
                }
            },
            .sensor_scramble, .weapon_enhance => if (pulse) {
                e.toggle_clock = fx.period;
                if (sp.wave) |wv| self.shockwaves.append(self.gpa, .{ .at = e.position, .blast = wv, .owner = e.id }) catch {};
                for (self.entities.items) |*o| {
                    if (!o.alive or !self.alliedTeams(e.team, o.team)) continue;
                    const ot = o.object_type orelse continue;
                    if (ot.kind != .ship and !types.isStation(ot.kind)) continue;
                    if (distance(o.position, e.position) - radiusOf(e) - radiusOf(o) > fx.radius) continue;
                    if (fx.toggle == .sensor_scramble) {
                        o.scrambled = fx.a / 100;
                        o.scramble_timer = fx.period + 0.5;
                    } else {
                        o.enhance_damage = fx.a;
                        o.enhance_range = fx.b;
                        o.enhance_timer = fx.period + 0.5;
                    }
                }
            },
            .point_defense => if (pulse) {
                // PointDefenseLaser: the nearest enemy torpedo in
                // range is shot down, one per shot delay.
                e.toggle_clock = @max(sp.cooldown, 0.5);
                var best: ?usize = null;
                var best_d: f32 = sp.range + radiusOf(e);
                for (self.shots.items, 0..) |s, k| {
                    const owner = self.getConst(s.shooter) orelse continue;
                    if (!self.hostile(e, owner)) continue;
                    const d = distance(s.position, e.position);
                    if (d <= best_d) {
                        best = k;
                        best_d = d;
                    }
                }
                if (best) |k| {
                    _ = self.shots.orderedRemove(k);
                } else for (self.special_shots.items, 0..) |s, k| {
                    const owner = self.getConst(s.owner) orelse continue;
                    if (!self.hostile(e, owner)) continue;
                    if (distance(s.position, e.position) > sp.range + radiusOf(e)) continue;
                    _ = self.special_shots.orderedRemove(k);
                    break;
                }
            },
            .flux_wave => if (pulse) {
                // FluxWave::Simulate: enemy crafts in the wave lose
                // weapons or engines for a while. A wave every shot
                // delay, each paid for.
                e.toggle_clock = @max(sp.cooldown, 1);
                if (e.special_energy < sp.cost) {
                    e.toggles &= ~(@as(u8, 1) << @intCast(i));
                    continue;
                }
                e.special_energy -= sp.cost;
                for (self.entities.items) |*o| {
                    if (!o.alive or !self.hostile(e, o)) continue;
                    if (distance(o.position, e.position) > fx.radius) continue;
                    self.timedDisable(o, if (self.rng.random().boolean()) 1 else 2, fx.duration);
                }
            },
        }
    }
}

/// Mines: the first enemy craft within reach is slowed (GravityMine::
/// Hit: SlowEffect::IncreaseEffect by slowPercent) and the mine goes.
pub fn updateMines(self: *World) void {
    var i: usize = 0;
    while (i < self.mines.items.len) {
        const m = &self.mines.items[i];
        m.life -= dt;
        var gone = m.life <= 0;
        if (!gone) for (self.entities.items) |*o| {
            if (!o.alive or !o.movement.canMove() or self.alliedTeams(m.team, o.team) or o.team <= 0) continue;
            if (distance(o.position, m.at) > m.radius + radiusOf(o)) continue;
            // SlowEffect::IncreaseEffect (0x60d9c0): the speeds are
            // multiplied by (1 - slowPercent / 100), never below half
            // the combat speed, and it stays (SlowEffect::Simulate
            // does nothing).
            o.slow = @min(1 - (1 - o.slow) * (1 - m.slow), 0.5);
            o.slow_timer = std.math.floatMax(f32);
            gone = true;
            break;
        };
        if (gone) {
            _ = self.mines.orderedRemove(i);
            continue;
        }
        i += 1;
    }
}

/// GameObject::isAlly: the same team, or allied teams.
pub fn alliedTeams(self: *const World, a: i32, b: i32) bool {
    if (a == b) return true;
    if (a <= 0 or b <= 0 or a >= economy.max_teams or b >= economy.max_teams) return false;
    return self.allied[@intCast(a)][@intCast(b)];
}

pub fn updateTemporals(self: *World) void {
    var i: usize = 0;
    while (i < self.temporals.items.len) {
        const t = &self.temporals.items[i];
        t.life -= dt;
        if (t.life <= 0) {
            _ = self.temporals.orderedRemove(i);
            continue;
        }
        i += 1;
    }
}

/// The player's special weapon order: fired now if it can be, else,
/// when only out of range of a target, the ship goes after the target
/// and fires once in range (the original's commanded special weapon,
/// fired from CraftProcess::Attack).
pub fn commandSpecial(self: *World, id: u32, index: usize, target_id: ?u32, point: ?[3]f32) SpecialError!void {
    self.useSpecialAt(id, index, target_id, point) catch |err| {
        if (err != error.OutOfRange) return err;
        const tid = target_id orelse return err;
        const e = self.get(id) orelse return err;
        if (!e.movement.canMove() or self.orderLocked(id)) return err;
        self.leaveGroup(e);
        e.duty = .special;
        e.pending_special = .{ .index = @intCast(index), .target = tid };
        e.attack = null;
        e.attack_ordered = false;
        if (self.get(tid)) |t| self.setGoal(e, t.position);
        e.self_goal = false;
        return;
    };
}

pub fn updatePendingSpecials(self: *World) void {
    for (self.entities.items) |*e| {
        const p = e.pending_special orelse continue;
        if (!e.alive or e.duty != .special) {
            e.pending_special = null;
            if (e.duty == .special) e.duty = .none;
            continue;
        }
        const t = self.get(p.target) orelse {
            self.endPendingSpecial(e);
            continue;
        };
        if (!t.targetable()) {
            self.endPendingSpecial(e);
            continue;
        }
        const id = e.id;
        if (self.useSpecialAt(id, p.index, p.target, null)) |_| {
            if (self.get(id)) |again| self.endPendingSpecial(again);
            continue;
        } else |err| switch (err) {
            // Keep closing in, or wait for the weapon to be ready.
            error.OutOfRange, error.NotReady => {},
            else => {
                self.endPendingSpecial(e);
                continue;
            },
        }
        if (e.goal == null or distance(e.goal.?, t.position) > 100) self.setGoal(e, t.position);
    }
}

pub fn endPendingSpecial(self: *World, e: *Entity) void {
    e.pending_special = null;
    if (e.duty == .special) e.duty = .none;
    if (e.alive) self.clearGoal(e);
}

/// BlackHoleCreator::Simulate (0x573980): the scale grows by
/// (max - initial) / expansionTime a second up to the maximum, stays
/// there for timeAtMaxSize, then shrinks by (max - initial) /
/// retractionTime; at the initial scale or below it is gone. Every
/// frame each craft whose centre is within radius x scale on the map
/// plane (x, z) takes (damageBase + random x damageVariance) x the
/// frame time, with the ordnance's threshold and crew modifiers.
pub fn updateBlackHoleFx(self: *World) void {
    var i: usize = 0;
    while (i < self.black_holes.items.len) {
        const h = &self.black_holes.items[i];
        const span = h.spec.max_scale - h.spec.initial_scale;
        if (h.expanding) {
            h.scale += dt * span / h.spec.expansion_time;
        } else h.scale -= dt * span / h.spec.retraction_time;
        if (h.scale >= h.spec.max_scale) {
            h.scale = h.spec.max_scale;
            h.hold -= dt;
            if (h.hold <= 0) h.expanding = false;
        }
        if (h.scale <= h.spec.initial_scale) {
            _ = self.black_holes.orderedRemove(i);
            continue;
        }
        const fx = h.*;
        const r = fx.spec.radius * fx.scale;
        const random = self.rng.random();
        for (self.entities.items) |*o| {
            const ot = o.object_type orelse continue;
            if (!o.targetable() or (ot.kind != .ship and !types.isStation(ot.kind))) continue;
            const dx = o.position[0] - fx.at[0];
            const dz = o.position[2] - fx.at[2];
            if (dx * dx + dz * dz > r * r) continue;
            self.hit_from = fx.at;
            self.hit_by = fx.owner;
            self.applyDamage(o, (fx.ordnance.damage + random.float(f32) * fx.ordnance.damage_variance) * dt, fx.ordnance);
            self.hit_from = null;
            self.hit_by = null;
        }
        i += 1;
    }
}
