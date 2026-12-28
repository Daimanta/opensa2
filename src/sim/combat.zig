//! Combat: attack and capture orders, targeting, chasing and manoeuvring,
//! weapons fire, damage and destruction, shots and shockwaves. World's
//! methods for this live here; World (world.zig) names each, so they are
//! called as world.method() as before.

const std = @import("std");
const world = @import("world.zig");
const World = world.World;
const fmath = @import("fmath.zig");
const types = @import("types.zig");
const economy = @import("economy.zig");
const strategic = @import("strategic.zig");
const AttackMode = world.AttackMode;
const Entity = world.Entity;
const Hit = world.Hit;
const attack_buffer = world.attack_buffer;
const close_enough_to_goal = world.close_enough_to_goal;
const craftClass = world.craftClass;
const dt = world.dt;
const dying_max_ticks = world.dying_max_ticks;
const flyby_length_modifier = world.flyby_length_modifier;
const guard_distance = world.guard_distance;
const max_specials = world.max_specials;
const medium_autonomy_tether = world.medium_autonomy_tether;
const tick_rate = world.tick_rate;
const transporter_min_crew = world.transporter_min_crew;
const transporter_range = world.transporter_range;
const aiEffectUse = World.aiEffectUse;
const beingRecycled = World.beingRecycled;
const dist3 = World.dist3;
const distance = World.distance;
const hostile = World.hostile;
const maxCrew = World.maxCrew;
const nearest = World.nearest;
const order = World.order;
const ownerTeam = World.ownerTeam;
const radiusOf = World.radiusOf;
const shieldFraction = World.shieldFraction;
const stop = World.stop;
const updateOfficers = World.updateOfficers;

/// Attack order: chase `target_id` (if movable) and fire until it dies.
/// Planets only for crafts with `canAttackPlanets`; nothing else for
/// those with `canOnlyAttackPlanets` (Craft::GetAction,
/// CraftProcess::Valid_Target 0x43a2f0).
pub fn mayAttack(e: *const Entity, t: *const Entity) bool {
    const et = e.object_type orelse return true;
    const is_planet = if (t.object_type) |target_type| target_type.kind == .planet else false;
    return if (is_planet) et.can_attack_planets else !et.can_only_attack_planets;
}

pub fn orderAttack(self: *World, id: u32, target_id: u32) void {
    if (self.orderLocked(id)) return;
    const t = self.get(target_id) orelse return;
    if (!t.targetable()) return;
    if (self.get(id)) |e| if (e.alive and e.weapons().len > 0 and id != target_id and t.visibleTo(e.team) and mayAttack(e, t)) {
        e.attack = target_id;
        e.attack_ordered = true;
        e.capture = self.attackCaptures(e, t);
        self.recordStationAttack(e.team, t);
        self.leaveGroup(e);
        if (e.duty != .guard and e.duty != .patrol) e.duty = .none;
    };
}

/// CraftProcess::Handle_New_Command (0x430efc): an attack order by an
/// assault ship (class ability 0x100000, the ODF's `assault = 1`)
/// becomes a capture when its team is a computer player or its special
/// weapon autonomy (CraftProcess +0x1c) is medium or high.
pub fn attackCaptures(self: *const World, e: *const Entity, t: *const Entity) bool {
    const et = e.object_type orelse return false;
    if (!et.assault or t.team == e.team) return false;
    return self.isComputer(e.team) or e.special_autonomy != .none;
}

/// Whether an attack the ship started itself is a capture: an idle
/// assault ship on red alert orders itself to attack (CraftProcess::Stop
/// 0x43447c), which becomes a capture like any attack order. On medium
/// autonomy only with more than half its crew (TransportAttack 0x437edc).
fn capturesOnItsOwn(self: *const World, e: *const Entity, t: *const Entity) bool {
    if (e.alert != .red or e.duty != .none or !free(e) or !self.attackCaptures(e, t)) return false;
    if (self.isComputer(e.team) or e.special_autonomy == .high) return true;
    const full = maxCrew(e);
    return full <= 0 or e.crew / full > 0.5;
}

/// The capture order (capture.odf, TRANSPORT_ATTACK): attack `target_id`
/// and beam boarding parties at it whenever its shields are down.
pub fn orderCapture(self: *World, id: u32, target_id: u32) void {
    if (self.orderLocked(id)) return;
    const t = self.get(target_id) orelse return;
    // A colonised planet is boarded by beaming alone (no attack).
    if (t.object_type) |pt| if (pt.kind == .planet) return self.orderTransport(id, target_id);
    if (!t.targetable() or maxCrew(t) <= 0) return;
    if (self.get(id)) |e| if (e.alive and id != target_id and t.team != e.team and t.visibleTo(e.team) and e.crew > transporter_min_crew and self.raceMayBeam(e, t)) {
        e.attack = target_id;
        e.attack_ordered = true;
        e.capture = true;
        self.recordStationAttack(e.team, t);
        self.leaveGroup(e);
        if (e.duty != .guard and e.duty != .patrol) e.duty = .none;
    };
}

/// A capture's tick (TransportAttack): on an ally or a ship already
/// taken it ends, but a transporter already beaming keeps going
/// (TransportAttack ends the command without Craft::StopTransport, and
/// TransporterSimulate beams on to a friend until it is full): the
/// captured ship is crewed. When a party can go (CanStartTransportingTo: crew
/// above 9, the target's shields down, in transporter range) the ship
/// holds and beams (Attack returns early: no firing); otherwise it
/// attacks as ordered.
pub fn updateCapture(self: *World, e: *Entity) void {
    const was_beaming = e.beaming;
    e.beaming = false;
    const id = e.attack orelse {
        e.capture = false;
        return;
    };
    const t = self.get(id).?;
    if (!e.attack_ordered) e.capture = was_beaming or capturesOnItsOwn(self, e, t);
    if (!e.capture) return;
    const friendly = t.team == e.team or (t.team > 0 and t.team < economy.max_teams and e.team > 0 and e.team < economy.max_teams and self.allied[@intCast(e.team)][@intCast(t.team)]);
    if (friendly) {
        e.capture = false;
        e.attack = null;
        e.attack_ordered = false;
        if (was_beaming and t.alive) {
            const timer = e.capture_timer;
            self.startDuty(e, .transport);
            e.duty_target = t.id;
            e.duty_timer = timer;
        }
        return;
    }
    // CanStartTransportingTo asks nothing of the target's crew: an enemy
    // with none left (a derelict) is boarded too.
    if (!t.alive or e.crew <= transporter_min_crew or beingRecycled(t) or t.shields >= 0.01 or !self.raceMayBeam(e, t)) return;
    if (distance(e.position, t.position) > transporter_range + radiusOf(e) + radiusOf(t)) return;
    if (self.sendParty(e, t, &e.capture_timer) == .stop) return;
    e.beaming = true;
    if (e.goal != null) self.clearGoal(e);
    e.speed = 0;
}

/// Marks the ships being boarded (Craft::TransporterPreSimulate
/// 0x4c7cf0), for the boarders' own team only: not for its allies.
pub fn markBoarded(self: *World) void {
    for (self.entities.items) |*e| e.boarded_by = 0;
    for (self.entities.items) |*e| {
        if (!e.alive or e.transporting == 0) continue;
        const team = ownerTeam(e);
        if (team < 0 or team >= economy.max_teams) continue;
        const t = self.get(e.transporting) orelse continue;
        // With its shields back up the transport is off
        // (TransporterSimulate 0x4c7ea5).
        if (!t.alive or t.shields >= 0.01 or self.friends(team, ownerTeam(t))) continue;
        t.boarded_by |= @as(u16, 1) << @intCast(team);
    }
}

/// Whether `e`'s team is boarding `t`.
pub fn boarding(e: *const Entity, t: *const Entity) bool {
    return e.team >= 0 and e.team < economy.max_teams and t.boarded_by & (@as(u16, 1) << @intCast(e.team)) != 0;
}

pub fn recordStationAttack(self: *World, by: i32, t: *const Entity) void {
    const ot = t.object_type orelse return;
    if (!types.isStation(ot.kind) or t.team == by) return;
    const n = economy.max_teams;
    if (by < 0 or by >= n or t.team < 0 or t.team >= n) return;
    const o: usize = @intCast(t.team);
    const b: usize = @intCast(by);
    if (!self.allied[o][b]) return;
    const now = @as(f32, @floatFromInt(self.tick)) * dt;
    if (self.station_attack_time[o][b] >= 0 and now - self.station_attack_time[o][b] <= 0.05) return;
    self.station_attacks[o][b] += 1;
    self.station_attack_time[o][b] = now;
}

/// Script damage to one system (DamageEngines etc.: an STDamage aimed
/// at it). Spared, like hits, by CraftCannotDie without
/// ButItCanBeDerelicted.
pub fn damageSystem(self: *World, id: u32, k: types.Subsystem, amount: f32) void {
    const e = self.get(id) orelse return;
    if (!e.alive or (e.cannot_die and !e.derelictable)) return;
    const i = @backingInt(k);
    const has = if (e.object_type) |t| t.subsystems[i] > 0 else false;
    if (!has) return;
    e.systems[i] = @max(e.systems[i] - amount, 0);
    if (e.systems[i] == 0) e.offline |= @as(u8, 1) << @intCast(i);
}

/// Keeps an ordered target until it dies; otherwise picks the one worth
/// most (`targetScore`) within reach.
pub fn updateTarget(self: *World, e: *Entity) void {
    // A cloaked ship (without a cloak enhancer's leave to fire) attacks
    // only on orders or when provoked, and drops its cloak to do so.
    const hiding = e.cloaked and e.cloak_fire <= 0;
    if (hiding and !e.attack_ordered and !leavesCloak(self, e)) {
        e.attack = null;
        return;
    }
    chooseTarget(self, e);
    if (!hiding) return;
    // CraftProcess::Attack (0x437cb5) calls Decloak once the target is
    // within weapon range (0x438a80 returns before that otherwise).
    const t = self.get(e.attack orelse return).?;
    if (self.mayFireAt(e, t) and edgeDistance(e, e.position, t) <= e.maxRange()) e.cloaked = false;
}

/// Whether a cloaked ship without an attack order goes for a target:
/// one sent to hunt; an idle one hit in the last second (CraftProcess::
/// Stop 0x43454b); a guard whose ward was (CraftProcess::Guard
/// 0x432be3). Moving or patrolling it stays cloaked.
fn leavesCloak(self: *const World, e: *const Entity) bool {
    return switch (e.duty) {
        .hunt => true,
        .guard => if (self.getConst(e.duty_target)) |g| g.alive and hitLately(self, g) else false,
        .none => (e.goal == null or e.self_goal) and hitLately(self, e),
        else => false,
    };
}

/// GameObject::WasAttackedWithin (0x4d1530) one second.
fn hitLately(self: *const World, e: *const Entity) bool {
    return e.last_hit_tick > 0 and self.tick - e.last_hit_tick <= tick_rate;
}

fn chooseTarget(self: *World, e: *Entity) void {
    const reach = self.targetReach(e);
    if (e.attack) |id| {
        const t = self.get(id).?;
        // CraftProcess::Valid_Target (0x43a2f0): a target that is no
        // longer an enemy (a derelict is neutral, Craft::
        // GetTeamRelation 0x4c9ba0) is dropped unless ordered.
        if (!t.targetable() or !t.visibleTo(e.team)) {
            e.attack = null;
            e.attack_ordered = false;
        } else if (!e.attack_ordered and (t.crewless() or !self.hostile(e, t))) {
            // (One it is just taking is left to updateCapture, which goes
            // on crewing it.)
            if (e.beaming and t.team == e.team) return;
            e.attack = null;
        } else if (e.attack_ordered or e.beaming) {
            return;
        } else if (!e.capture and boarding(e, t)) {
            // Only a capture may keep a ship its team is boarding (the
            // `true` for ChooseAValidTarget at 0x437bb6): others pick again.
        } else if (reach != null and self.teamSees(e, t) and edgeDistance(e, reach.?.centre, t) <= reach.?.radius) {
            // On red alert a free ship follows the best target
            // (ChooseAValidTarget 0x43a859), assessed every 2 s
            // (CombatSituation::Assess 0x42dbc0); all others keep theirs
            // (Update_Who_To_Fire_At 0x43abe0).
            const assess = (self.tick + e.id) % (2 * tick_rate) == 0;
            if (!(assess and e.alert == .red and e.duty == .none and free(e))) return;
            const best = self.get(self.bestTarget(e, reach.?) orelse return).?;
            // Not between equals.
            if (targetScore(best) > targetScore(t)) e.attack = best.id;
            return;
        }
        e.attack = null;
    }
    if (reach) |r| e.attack = self.bestTarget(e, r);
    if (e.attack == null) if (provoker(self, e)) |by| {
        e.attack = by;
        e.attack_ordered = true;
        e.capture = self.attackCaptures(e, self.get(by).?);
    };
}

/// Whether the ship may leave where it is for a target of its own.
fn free(e: *const Entity) bool {
    if (!e.movement.canMove() or e.job != null or e.mine_state != .off or e.trade_leg != .off or e.retreating) return false;
    if (e.goal != null and !e.self_goal) return false;
    return switch (e.duty) {
        .none, .guard, .patrol, .hunt => true,
        else => false,
    };
}

/// Whom an idle ship without a target goes after: who hit it in the last
/// second (CraftProcess::Stop 0x434488), or hit a friend within its
/// sensors (AlliesEngagedInCombat 0x433fe0). It is an attack order.
fn provoker(self: *World, e: *const Entity) ?u32 {
    if (e.alert == .green or e.duty != .none or !free(e) or e.weapons().len == 0) return null;
    if (attackerOf(self, e, e)) |by| return by;
    const scan = self.scanRange(e);
    for (self.entities.items) |*o| {
        if (o.id == e.id or !o.alive or !self.friends(e.team, o.team)) continue;
        if (!hitLately(self, o) or distance(e.position, o.position) > scan) continue;
        if (attackerOf(self, e, o)) |by| return by;
    }
    return null;
}

/// The enemy of `e` that hit `victim` in the last second.
fn attackerOf(self: *World, e: *const Entity, victim: *const Entity) ?u32 {
    if (!hitLately(self, victim)) return null;
    const by = self.get(victim.last_attacker) orelse return null;
    if (!by.targetable() or !by.visibleTo(e.team) or !self.hostile(e, by) or !mayAttack(e, by)) return null;
    return by.id;
}

/// Whether `e`'s team sees `t` now. CraftProcess::Valid_Target
/// (0x43a2f0) refuses a target the team does not see, so a gun that
/// outranges its ship's sensors needs a spotter.
pub fn teamSees(self: *const World, e: *const Entity, t: *const Entity) bool {
    if (!t.visibleTo(e.team)) return false;
    if (!self.fog or e.team <= 0 or e.team >= economy.max_teams) return true;
    return t.seenBy(e.team);
}

/// Whether `e` may fire at `t`: seen, or ordered for a computer player
/// (CraftProcess::ChooseAValidTarget 0x43a8f2 lets IsAIControlled ships
/// fire at an ordered target they do not see).
pub fn mayFireAt(self: *const World, e: *const Entity, t: *const Entity) bool {
    if (self.teamSees(e, t)) return true;
    return e.attack_ordered and e.team >= 0 and e.team < economy.max_teams and self.ai[@intCast(e.team)] != null;
}

/// CombatSituation::Assess (0x42e1e4): `attackPower` over the shields
/// left (at least 1). Strong ships without shields come first, unarmed
/// ones last; neither distance nor hull counts.
pub fn targetScore(t: *const Entity) f32 {
    const power = if (t.object_type) |x| x.attack_power else 0;
    return power / @max(t.shields, 1);
}

/// The hostile target worth most that the team sees within `r`; of equal
/// ones the nearest (the original: the first in its map squares).
/// Ships its team is boarding are left out (Assess 0x42e281).
pub fn bestTarget(self: *World, e: *const Entity, r: Reach) ?u32 {
    return bestTargetOf(self, e, r, false);
}

fn bestTargetOf(self: *World, e: *const Entity, r: Reach, boarded_too: bool) ?u32 {
    var best: ?u32 = null;
    var best_score: f32 = -1;
    var best_d: f32 = std.math.floatMax(f32);
    for (self.entities.items) |*o| {
        if (!o.targetable() or !self.hostile(e, o) or !mayAttack(e, o) or !self.teamSees(e, o)) continue;
        if (!boarded_too and boarding(e, o)) continue;
        if (edgeDistance(e, r.centre, o) > r.radius) continue;
        const score = targetScore(o);
        const d = distance(e.position, o.position);
        if (score > best_score or (score == best_score and d < best_d)) {
            best = o.id;
            best_score = score;
            best_d = d;
        }
    }
    return best;
}

/// CraftProcess::Update_Who_To_Fire_At (0x43abe0) measures between the
/// hulls: the distance less both bounding radii.
pub fn edgeDistance(e: *const Entity, centre: [3]f32, t: *const Entity) f32 {
    return distance(centre, t.position) - radiusOf(e) - radiusOf(t);
}

const return_fire_seconds = 15;

pub const Reach = struct { centre: [3]f32, radius: f32 };

/// Where a ship picks its own targets: weapon range around itself; on
/// red alert, mobile ships reach further by their movement autonomy;
/// guards cover what they guard; hunters everything they can see.
/// Null on green alert (it fires only when ordered).
pub fn targetReach(self: *World, e: *const Entity) ?Reach {
    const range = e.maxRange();
    if (range <= 0 or e.alert == .green) return null;
    if (e.retreating) return .{ .centre = e.position, .radius = range };
    const scan = @max(self.scanRange(e), range);
    const mobile = e.movement.canMove();
    switch (e.duty) {
        .guard => if (self.get(e.duty_target)) |g| if (g.alive) {
            return .{ .centre = g.position, .radius = range + guard_distance };
        },
        .hunt => return .{ .centre = e.position, .radius = scan },
        .decommission, .transport, .repair, .mend, .wormhole, .colonize, .special => return .{ .centre = e.position, .radius = range },
        else => {},
    }
    // A ship under way fires at what it passes. (The original may pick a
    // target it cannot reach here, and then holds its fire.)
    if (e.alert == .red and mobile and free(e)) switch (e.move_autonomy) {
        .low => {},
        .medium => return .{ .centre = e.post orelse e.position, .radius = @min(medium_autonomy_tether + range, scan + medium_autonomy_tether) },
        .high => return .{ .centre = e.position, .radius = scan },
    };
    return .{ .centre = e.position, .radius = range };
}

/// Ships go after targets they picked themselves (red alert, hunters,
/// guards) and, with nothing to do, return to their post.
pub fn pursue(self: *World, e: *Entity) void {
    if (!e.movement.canMove() or e.attack_ordered or e.job != null or e.mine_state != .off or e.trade_leg != .off) return;
    // Orders that move the ship themselves keep it (the original's
    // CraftProcess does nothing else for them; weapons still fire at
    // what is in reach).
    switch (e.duty) {
        .transport, .repair, .mend, .decommission, .colonize, .wormhole, .land, .special => return,
        else => {},
    }
    // Obeying a move order.
    if (e.goal != null and !e.self_goal) return;
    if (e.retreating or e.beaming) return;
    const chases = e.duty == .hunt or e.duty == .guard or e.duty == .patrol or
        (e.alert == .red and e.move_autonomy != .low);
    if (e.attack) |id| {
        if (!chases) return;
        const t = self.get(id).?;
        if (tooFar(e, t)) {
            const at = attackLocation(e, t);
            if (e.goal == null or distance(e.goal.?, at) > 200) {
                self.setGoal(e, at);
                e.self_goal = true;
            }
        } else if (e.attack_mode != .direct) {
            self.maneuver(e, t);
            e.self_goal = true;
        } else if (e.goal != null) {
            self.clearGoal(e);
            e.speed = 0;
        }
        return;
    }
    if (e.duty != .none) return;
    if (e.post) |p| if (e.goal == null and distance(e.position, p) > close_enough_to_goal * 2) {
        self.setGoal(e, p);
        e.self_goal = true;
    };
}

/// Special weapons fired on the ship's own: high autonomy whenever one
/// is ready, medium only at a commanded target or when badly hurt.
/// Offensive specials go at the current target, regeneration when the
/// hull is below half; self-destruct, cloak, speed boost and cloak
/// detection are never used on their own.
/// Whether the ship's team has what the tech tree asks for the special
/// weapon (Weapon::IsAvailable 0x66f050 asks TechnologyTree::Available).
pub fn specialAvailable(self: *const World, e: *const Entity, sp: anytype) bool {
    return self.techAllows(e.team, sp.odf);
}

/// Whether the special goes at the ship's target when used on its own.
fn aimsAtTarget(sp: types.Special) bool {
    return switch (sp.kind) {
        .damage, .hold, .black_hole, .temporal, .ion_storm, .shield_disruptor => true,
        .effect => switch (sp.fx.effect) {
            .toggle, .invincible, .hyper, .repair, .add_shields, .add_energy, .separate, .fuse, .teleport, .mass_teleport => false,
            else => true,
        },
        else => false,
    };
}

pub fn autoSpecials(self: *World, e: *Entity) void {
    if (e.special_autonomy == .none or !e.complete()) return;
    var buf: [max_specials]types.Special = undefined;
    const list = self.specialsOf(e, &buf);
    if (list.len == 0) return;
    const t = e.object_type orelse return;
    const hurt = t.max_health > 0 and e.health < t.max_health * 0.5;
    for (list, 0..) |sp, i| {
        if (e.special_cooldowns[i] > 0 or e.special_energy < sp.cost) continue;
        if (!self.specialAvailable(e, sp)) continue;
        // AIFireSpecialWeapons (0x4386e0): not at a ship the team is
        // boarding, but `ignoreValidAsTarget` weapons choose among all.
        const chosen = e.attack;
        if (sp.ignore_boarding and !e.attack_ordered and e.alert != .green) {
            if (bestTargetOf(self, e, .{ .centre = e.position, .radius = sp.range }, true)) |b| {
                if (boarding(e, self.get(b).?)) e.attack = b;
            }
        } else if (chosen) |id| {
            if (!sp.ignore_boarding and aimsAtTarget(sp) and boarding(e, self.get(id).?)) continue;
        }
        const aimed = e.attack;
        defer if (e.attack == aimed) {
            e.attack = chosen;
        };
        switch (sp.kind) {
            .damage, .hold => {
                const target = e.attack orelse continue;
                if (e.special_autonomy == .medium and !e.attack_ordered and !hurt) continue;
                const target_e = self.get(target).?;
                if (target_e.team == e.team or !self.mayFireAt(e, target_e)) continue;
                self.useSpecial(e.id, i, target) catch {};
            },
            // RegenerationWeaponClass::CombatUtility (0x6633e0): with
            // 100 special energy, under attack in the last second and
            // shields at half or less.
            .regeneration => if (e.special_energy >= 100 and self.tick - e.last_hit_tick <= tick_rate and shieldFraction(e) <= 0.5) {
                self.useSpecial(e.id, i, null) catch {};
            },
            // BlackHoleCreatorClass, TemporalDisplacementClass,
            // IonStormTorpedoClass: worth it where enemies gather
            // (opensa2: two or more for the black hole and the ion
            // storm, three for temporal displacement, around the
            // current target).
            .black_hole, .temporal, .ion_storm => if (e.attack) |tid| if (self.get(tid)) |te| if (self.hostile(e, te)) {
                const r: f32 = switch (sp.kind) {
                    .black_hole => sp.black_hole.radius * sp.black_hole.max_scale,
                    .temporal => sp.value,
                    else => sp.value,
                };
                const centre = if (sp.kind == .black_hole and !sp.black_hole.center_on_target) e.position else te.position;
                var n: usize = 0;
                for (self.entities.items) |*o| {
                    if (o.alive and self.hostile(e, o) and distance(o.position, centre) <= r) n += 1;
                }
                const need: usize = if (sp.kind == .temporal) 3 else 2;
                if (n >= need) {
                    if (sp.target_location) {
                        self.useSpecialAt(e.id, i, null, te.position) catch {};
                    } else if (sp.need_target) {
                        self.commandSpecial(e.id, i, tid, null) catch {};
                    } else self.useSpecial(e.id, i, null) catch {};
                }
            },
            // ShieldDisruptorClass: at a target whose shields are up.
            .shield_disruptor => if (e.attack) |tid| if (self.get(tid)) |te| if (self.hostile(e, te) and te.shields > 0) {
                if (e.special_autonomy != .medium or e.attack_ordered or hurt) self.useSpecial(e.id, i, tid) catch {};
            },
            // SelfDestructClass: below a fifth of the hull, with crew.
            .self_destruct => if (e.special_autonomy == .high and e.destruct_timer <= 0 and t.max_health > 0 and e.health / t.max_health < 0.2 and e.crew >= 1 and e.attack != null) {
                self.useSpecial(e.id, i, null) catch {};
            },
            // Effects aimed at enemies: at the current target, or
            // (area weapons) when it is in reach. The others follow
            // their classes' CombatUtility (aiEffectUse).
            .effect => if (!self.aiEffectUse(e, i, sp, hurt)) switch (sp.fx.effect) {
                .disable, .disable_random, .drain, .vampire, .convert, .take_over, .rabid, .crew_disrupt, .kill_crew, .board => {
                    const target = e.attack orelse continue;
                    if (e.special_autonomy == .medium and !e.attack_ordered and !hurt) continue;
                    const target_e = self.get(target).?;
                    if (!self.hostile(e, target_e) or !self.mayFireAt(e, target_e)) continue;
                    if (sp.area) |area| {
                        if (distance(e.position, target_e.position) - radiusOf(e) - radiusOf(target_e) > area.range) continue;
                        self.useSpecial(e.id, i, null) catch {};
                    } else self.useSpecial(e.id, i, target) catch {};
                },
                else => {},
            },

            else => {},
        }
    }
}

/// Computer players' ships with too little crew head for the nearest
/// own starbase or shipyard and stop chasing until they have more.
pub fn updateRetreat(self: *World, e: *Entity) void {
    if (e.team < 0 or e.team >= economy.max_teams or self.ai[@intCast(e.team)] == null) return;
    if (!e.movement.canMove()) return;
    const full = maxCrew(e);
    if (full <= 0) return;
    const ratio = self.race_crew[@intCast(e.team)].retreat;
    const f = e.crew / full;
    if (e.retreating) {
        if (f > ratio * 2) e.retreating = false;
        return;
    }
    if (f >= ratio or ratio <= 0) return;
    var home: ?[3]f32 = null;
    var best: f32 = std.math.floatMax(f32);
    for (self.entities.items) |*o| {
        if (!o.alive or o.team != e.team or !o.complete()) continue;
        const ot = o.object_type orelse continue;
        if (ot.kind != .starbase and ot.kind != .shipyard) continue;
        const d = distance(e.position, o.position);
        if (d < best) {
            best = d;
            home = o.position;
        }
    }
    e.retreating = true;
    e.attack = null;
    e.attack_ordered = false;
    e.duty = .none;
    self.leaveGroup(e);
    if (home) |h| {
        self.setGoal(e, h);
        e.self_goal = false;
    }
}

/// Ordered attacks move into range of the target.
/// CraftProcess::ShouldWeMoveCloserToTarget (0x438a80): closer while
/// the gap between the hulls (centre distance less both bounding
/// radii) is more than the weapon range less max(0.2 x range + 5,
/// ATTACK_BUFFER 50). The attack patterns keep their own reach.
/// CraftProcess::ChooseAValidTarget (0x43a4f0) sets the attack
/// location: on the near side of the target, both bounding radii plus
/// sk_ATTACK_BUFFER (50) from its centre, towards the ship.
pub fn attackLocation(e: *const Entity, t: *const Entity) [3]f32 {
    var d: [3]f32 = .{ e.position[0] - t.position[0], e.position[1] - t.position[1], e.position[2] - t.position[2] };
    const len = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
    if (len < 1e-3) return t.position;
    const off = radiusOf(t) + radiusOf(e) + attack_buffer;
    for (&d) |*c| c.* = c.* / len * off;
    return .{ t.position[0] + d[0], t.position[1] + d[1], t.position[2] + d[2] };
}

/// CraftProcess::ShouldWeMoveCloserToTarget (0x438a80): closer while
/// the gap between the hulls is more than the range less a buffer of
/// max(0.2 x range + 5, sk_ATTACK_BUFFER).
pub fn tooFar(e: *const Entity, t: *const Entity) bool {
    const range = e.maxRange();
    const gap = distance(e.position, t.position) - radiusOf(e) - radiusOf(t);
    if (e.attack_mode != .direct) return gap > range * 1.1;
    return gap > range - @max(0.2 * range + 5, attack_buffer);
}

pub fn chase(self: *World, e: *Entity) void {
    if (!e.attack_ordered or !e.movement.canMove()) return;
    if (self.heldInFormation(e)) return;
    const t = self.get(e.attack.?).?;
    if (tooFar(e, t)) {
        // Re-plan only when the target has moved away from the goal.
        const at = attackLocation(e, t);
        if (e.goal == null or distance(e.goal.?, at) > 200) self.setGoal(e, at);
    } else if (e.attack_mode != .direct) {
        self.maneuver(e, t);
    } else if (e.goal != null) {
        self.clearGoal(e);
        e.speed = 0;
    }
}

/// The next waypoint of the attack pattern around `t`, once the last
/// one is reached.
pub fn maneuver(self: *World, e: *Entity, t: *const Entity) void {
    if (e.goal != null and distance(e.goal.?, t.position) < e.maxRange() * 1.5) return;
    const range = @max(e.maxRange(), 50);
    e.maneuver_step +%= 1;
    const point: [3]f32 = switch (e.attack_mode) {
        .direct => return,
        .circle => blk: {
            // CircleStaticDogfight (0x4396c0): the radius is the
            // smaller of the ship's range and cfgDOGFIGHT_RADIUS_
            // MODIFIER x the target's radius, at least 200.
            const r = @max(@min(range, self.combat_cfg.dogfight_radius_modifier * radiusOf(t)), 200);
            break :blk self.circlePoint(e, t.position, r);
        },
        .cloverleaf => blk: {
            // CloverleafDogfight (0x4397a0): with the target's radius
            // x 1.42, lobes of the smaller of the range and
            // cfgCLOVERLEAF_RADIUS_MODIFIER x that (halved to fit the
            // scan range, at least 50). Clover_Leaf_Attack_Pattern
            // (0x439ba0) circles one of four lobe centres, (lobe +
            // radius) x 0.704 out from the target along the map's
            // axes: the one on the ship's side.
            const rt = radiusOf(t) * 1.42;
            const scan = @max(self.scanRange(e), range);
            var lobe = @min(range, self.combat_cfg.cloverleaf_radius_modifier * rt);
            if (2 * lobe + rt > scan) lobe = (scan - rt) * 0.5;
            lobe = @max(lobe, 50);
            const d = (lobe + rt) * 0.7041;
            const dx = e.position[0] - t.position[0];
            const dz = e.position[2] - t.position[2];
            var c = t.position;
            if (@abs(dx) > @abs(dz)) {
                c[0] += if (dx < 0) -d else d;
            } else {
                c[2] += if (dz < 0) -d else d;
            }
            break :blk self.circlePoint(e, c, lobe);
        },
        .flyby => blk: {
            // FlybyStaticDogfight (0x439880), Flyby_Static_Target
            // (0x43a050): passes beside the target, the smaller of the
            // range and twice both radii off it on a side chosen once,
            // on from the last pass's end (the anchor) until
            // 0.8 x the range past it; then the next pass.
            const off = @min(range, 2 * (radiusOf(t) + radiusOf(e)));
            const anchor = e.position;
            const vx = t.position[0] - anchor[0];
            const vz = t.position[2] - anchor[2];
            const vl = @max(@sqrt(vx * vx + vz * vz), 1e-3);
            const side: f32 = if (e.id % 2 == 0) 1 else -1;
            const sx = t.position[0] + vz / vl * off * side;
            const sz = t.position[2] - vx / vl * off * side;
            const wx = sx - anchor[0];
            const wz = sz - anchor[2];
            const wl = @max(@sqrt(wx * wx + wz * wz), 1e-3);
            const k = (flyby_length_modifier * range + wl - off) / wl;
            var p: [3]f32 = .{ anchor[0] + wx * k, t.position[1], anchor[2] + wz * k };
            self.clampToMap(&p);
            break :blk p;
        },
    };
    self.setGoal(e, point);
}

/// Circle_Static_Target (0x439de0): the point on the circle round
/// `centre` ANCHOR_PURSUIT_POINT_ANGLE on from the ship's bearing,
/// at the centre's height, kept on the map.
pub fn circlePoint(self: *const World, e: *const Entity, centre: [3]f32, r: f32) [3]f32 {
    const here = fmath.atan2(e.position[0] - centre[0], e.position[2] - centre[2]);
    const a = here + self.combat_cfg.anchor_pursuit_angle;
    var p: [3]f32 = .{ centre[0] + fmath.sin(a) * r, centre[1], centre[2] + fmath.cos(a) * r };
    self.clampToMap(&p);
    return p;
}

/// Terrain::Keep_Point_On_Map: inside the map's bounds.
pub fn clampToMap(self: *const World, p: *[3]f32) void {
    const b = self.bounds orelse return;
    p[0] = std.math.clamp(p[0], b[0][0], b[1][0]);
    p[2] = std.math.clamp(p[2], b[0][2], b[1][2]);
}

pub fn setAttackMode(self: *World, id: u32, mode: AttackMode) void {
    if (self.get(id)) |e| {
        e.attack_mode = mode;
        e.maneuver_step = 0;
    }
}

pub fn fireWeapons(self: *World, e: *Entity) void {
    const weapons = e.weapons();
    for (e.cooldowns[0..weapons.len]) |*c| c.* = @max(c.* - dt, 0);
    var t = self.get(e.attack orelse return).?;
    // CraftProcess::Fire_At_Regular (0x43af94): on yellow alert only
    // ordered targets, unless hit in the last 15 s.
    if (e.alert == .yellow and !e.attack_ordered and
        (e.last_hit_tick == 0 or self.tick - e.last_hit_tick > return_fire_seconds * tick_rate)) return;
    // An ordered target out of sight: at the best enemy in range
    // instead, if any.
    if (!self.mayFireAt(e, t)) t = self.get(self.bestTarget(e, .{ .centre = e.position, .radius = e.maxRange() }) orelse return).?;
    // Fire_At_Regular (0x43af75): never at a ship the team is boarding,
    // ordered or not.
    if (boarding(e, t)) return;
    // Weapon::mAbleToHit (0x66f8c0): in range when within the weapon's
    // range plus both bounding radii.
    const d = distance(e.position, t.position) - radiusOf(e) - radiusOf(t);
    for (weapons, 0..) |w, i| {
        if (e.cooldowns[i] > 0 or d > w.range) continue;
        if (w.fire_arc) |arc| {
            var diff = fmath.atan2(t.position[0] - e.position[0], t.position[2] - e.position[2]) - e.heading;
            while (diff > std.math.pi) diff -= std.math.tau;
            while (diff < -std.math.pi) diff += std.math.tau;
            if (@abs(diff) > arc) continue;
        }
        // WeaponClass::GetShotDelay (0x665740): shotDelay x (1 + up
        // to 5% at random) x the team's delay factor (1 here).
        const jitter = 1 + self.rng.random().float(f32) * 0.05;
        e.cooldowns[i] = w.shot_delay * self.teamUpgrades(e.team).shot_delay * jitter * self.crewMultiplier(e, .weapon) / (if (e.hyper > 0) @max(e.hyper_mods[0], 0.01) else 1);
        // One shot per volley; hardpoints are only where it can come from
        // (assumption: firing all of them made Galaxy phasers 8x too strong).
        self.fire(e, t, w, @intCast(i));
    }
}

/// Weapon::mWillShotHit (0x66fb30). A target that cannot move is
/// always hit. Otherwise the weapon's chance against the target's
/// class (its `hitChance` lookup), plus for the shooter and for the
/// target: the moving modifier x speed / top speed and the stopped
/// modifier x the rest. A shot hits when a random number in [0, 1) is
/// below that, so no clamping.
pub fn hitChance(w: *const types.Weapon, e: *const Entity, t: *const Entity) f32 {
    if (!t.canMove()) return 2;
    var chance = types.hitChanceAgainst(w, t.odf);
    const sf = speedFraction(e);
    chance += sf * w.shooter_moving_modifier + (1 - sf) * w.shooter_stopped_modifier;
    const tf = speedFraction(t);
    chance += tf * w.target_moving_modifier + (1 - tf) * w.target_stopped_modifier;
    // TimedSensorScrambler on the target (mWillShotHit subtracts it).
    if (t.scramble_timer > 0) chance -= t.scrambled;
    // TimedHyper's hit modifier.
    return chance * (if (e.hyper > 0) e.hyper_mods[5] else 1);
}

/// Weapon::mBestOwnerHardpoint (0x66fd40): a shot leaves from the
/// weapon's hardpoint nearest the target (the centre when the host
/// has no models).
pub fn muzzleOf(self: *const World, e: *const Entity, w: *const types.Weapon, at: [3]f32) [3]f32 {
    const f = self.hardpoint_at orelse return e.position;
    var best = e.position;
    var best_d = std.math.inf(f32);
    for (w.hardpoint_names) |name| if (f(self, e.id, name)) |hp| {
        const d = distance(hp, at);
        if (d < best_d) {
            best_d = d;
            best = hp;
        }
    };
    return best;
}

/// A new shot's heading: at the target, or for a miss past it (60
/// units to the side at the target).
pub fn shotHeading(from: [3]f32, at: [3]f32, hits: bool) [3]f32 {
    var d: [3]f32 = undefined;
    for (0..3) |k| d[k] = at[k] - from[k];
    if (!hits) {
        // Sideways: perpendicular to the line on the map plane.
        const flat = @max(@sqrt(d[0] * d[0] + d[2] * d[2]), 1e-3);
        const side: [2]f32 = .{ d[2] / flat * 60, -d[0] / flat * 60 };
        d[0] += side[0];
        d[2] += side[1];
    }
    const len = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
    if (len < 1e-3) return .{ 0, 0, 1 };
    return .{ d[0] / len, d[1] / len, d[2] / len };
}

/// Speed over top speed, at most 1 (0 for what cannot move).
pub fn speedFraction(e: *const Entity) f32 {
    const top = e.movement.max_speed;
    if (top <= 0) return 0;
    return @min(@abs(e.speed) / top, 1);
}

pub fn fire(self: *World, e: *Entity, t: *Entity, w: types.Weapon, mount: u8) void {
    self.fired.append(self.gpa, .{ .shooter = e.id, .mount = mount }) catch {};
    const random = self.rng.random();
    const hits = random.float(f32) < hitChance(&w, e, t);
    const o = w.ordnance;
    // Ordnance::PrecomputeDamage (0x58f2d0): damageBase + a random
    // share of damageVariance (never less than the base).
    // Ordnance::mApplyDamage: x the shooter's team weapon upgrade.
    const amount = (types.damageAgainst(&o, t.odf) + random.float(f32) * o.damage_variance) * (if (e.hyper > 0) e.hyper_mods[3] else 1) * (if (e.enhance_timer > 0) e.enhance_damage else 1) * self.teamUpgrades(e.team).damage;
    if (o.instant()) {
        if (hits) {
            self.hit_from = e.position;
            self.hit_by = e.id;
            self.applyDamage(t, amount, o);
            self.hit_from = null;
            self.hit_by = null;
        }
        self.beams.append(self.gpa, .{ .shooter = e.id, .target = t.id, .mount = mount, .hits = hits, .tick = self.tick, .duration = @min(o.life_span, 2) }) catch {};
    } else {
        self.shots.append(self.gpa, .{
            .shooter = e.id,
            .target = t.id,
            .position = self.muzzleOf(e, &w, t.position),
            .speed = o.speed,
            .life = o.life_span,
            .damage = amount,
            .hits = hits,
            .mount = mount,
            .ordnance = o,
            // Artillery (targetLocation) goes for where the target is
            // now; it may have moved on when the shell lands.
            .aim = if (o.blast != null) t.position else null,
            .dir = shotHeading(self.muzzleOf(e, &w, t.position), t.position, hits),
        }) catch {};
    }
}

/// Destroys `e`; everything within its blast radius takes its maximum
/// hull as damage (assumption: the ODFs give only the radius).
pub fn selfDestruct(self: *World, e: *Entity) void {
    const t = e.object_type orelse return;
    const blast: types.Ordnance = .{ .damage = t.max_health };
    e.destruct_timer = 0;
    for (self.entities.items) |*o| {
        if (o.id == e.id or !o.alive) continue;
        if (distance(o.position, e.position) <= e.destruct_radius) self.applyDamage(o, t.max_health, blast);
    }
    self.applyDamage(e, e.health + e.shields + 1, .{ .ignore_shield = true, .damage = 0 });
    // Force the hull hit (the hit table may pick a subsystem).
    if (e.alive) {
        e.health = 0;
        self.applyDamage(e, 1, .{ .ignore_shield = true });
    }
}

pub fn applyDamage(self: *World, t: *Entity, amount_in_raw: f32, o: types.Ordnance) void {
    if (!t.alive) return;
    if (self.dev.god and t.team == 1) return;
    // TimedInvincible.
    if (t.invincible > 0) return;
    var amount_in = amount_in_raw;
    // ReflectWeapon: while on, reflectionRatio of each hit is turned
    // away and reflectHitOwnerRatio of that goes back to the shooter.
    if (self.reflectOf(t)) |r| if (self.hit_by) |by| {
        const turned = amount_in * r.a;
        amount_in -= turned;
        if (self.get(by)) |s| if (s.alive and s.id != t.id and s.reflect_depth == 0) {
            s.reflect_depth = 1;
            const saved = self.hit_by;
            self.hit_by = t.id;
            self.applyDamage(s, turned * r.b, o);
            self.hit_by = saved;
            s.reflect_depth = 0;
        };
    };
    // CraftCannotDie without ButItCanBeDerelicted: hits take hull and
    // shields only, never crew or systems.
    const spared = t.cannot_die and !t.derelictable;
    const crew_before = t.crew;
    const systems_before = t.systems;
    const offline_before = t.offline;
    defer if (spared and t.alive) {
        t.crew = crew_before;
        t.systems = systems_before;
        t.offline = offline_before;
    };
    t.last_hit_tick = self.tick;
    if (self.hit_by) |by| t.last_attacker = by;
    // GameObject::registerTargetHit / registerOwnerHit (0x4d1250,
    // 0x4d14e0): an ordnance hit makes the target's team hear
    // PlanetAttack, BaseUnderAttack or EnemyEngaged, and the shooter's
    // EnemyEngaged (each event's TriggerInterval keeps them apart).
    if (self.hit_by) |by| if (ownerTeam(t) > 0) {
        const kind = if (t.object_type) |x| x.kind else .ship;
        self.say(if (kind == .planet) .PlanetAttack else if (types.isStation(kind)) .BaseUnderAttack else .EnemyEngaged, t);
        if (self.getConst(by)) |owner| if (owner.team > 0) self.say(.EnemyEngaged, owner);
    };
    if (self.hit_by) |by| {
        if (craftClass(t) != null and self.log.mayJoin(t.id, self.tick)) {
            const l = self.landmarkOf(t);
            self.log.hit(self.gpa, l.id, l.place, t.id, by, self.tick);
        }
    }
    var amount = amount_in * self.damage_scale;
    if (t.team == 1) amount *= self.user_damage;
    const tt_ = t.object_type;
    const shields_before = t.shields;
    var through = false;
    defer if (t.alive or shields_before > 0) {
        const shield_hit = shields_before > 0 and !o.ignore_shield;
        self.hits.append(self.gpa, .{
            .target = t.id,
            .from = self.hit_from,
            .shield = shield_hit,
            .shields_down = shields_before > 0 and t.shields <= 0,
            .geometry = o.shield_geometry,
            .duration = o.shield_duration,
            .hull = through,
        }) catch {};
    };
    // Craft::DamageAlloc (0x4c5bb0). With the shields up they take
    // the absorbed part (shieldProtection); the rest, and whatever the
    // shields could not hold, goes on to a system, the crew or the hull.
    var rest = amount;
    if (t.shields > 0 and !o.ignore_shield) {
        const absorb = self.shieldAbsorption(t);
        const part = amount * absorb;
        rest = amount - part;
        // Shield Threshold Exceeded: crew dies (only when the shields
        // let something through and the ordnance has a threshold).
        const excess = part - o.damage_threshold;
        if (absorb < 1 and o.damage_threshold > 0 and excess > 0) {
            const sane = if (tt_) |x| x.sane_crew_loss else false;
            const k = if (sane and t.crew > 100)
                o.shield_crew_modifier * excess * 0.99999 + @min(excess, 1)
            else
                o.shield_crew_modifier * t.crew * excess * 0.01 + @min(excess, 1);
            killCrew(t, @min(k, excess));
        }
        t.shields -= part;
        if (t.shields < 0) rest -= t.shields;
    }
    if (rest > 0) {
        through = true;
        self.damageLocation(t, rest, o);
    }
    // Shields Down: they stay down for shieldDelay after each hit
    // that finds them at zero.
    if (t.shields <= 0) {
        t.shields = 0;
        if (tt_) |x| t.shield_wait = x.shield_delay;
    }
    t.crew = @max(t.crew, 0);
    if (!spared and t.crew < crew_before) self.log.add(.crew_killed, t.team, crew_before - t.crew);
    if (t.health <= 0 and t.cannot_die) t.health = 1;
    if (t.health <= 0) self.destroy(t);
}

/// How much of a hit the shields take (Craft +0x1d0,
/// CraftClass::GetShieldAbsorption 0x4c0d30): `shieldProtection`,
/// by default RTS_CFG.h's SHIELD_DAMAGE_PROTECTION.
pub fn shieldAbsorption(self: *const World, t: *const Entity) f32 {
    const x = t.object_type orelse return 1;
    const p = x.shield_protection orelse self.combat_cfg.shield_protection;
    // CraftClass::GetShieldAbsorption (0x4c0d30): the team's upgrade
    // divides what gets through.
    return 1 - (1 - p) / @max(self.teamUpgrades(t.team).shield_div, 0.01);
}

/// Where a hit that got past the shields lands
/// (Craft::DetermineHitLocation 0x4c5820) and what it does there.
pub fn damageLocation(self: *World, t: *Entity, amount: f32, o: types.Ordnance) void {
    const x = t.object_type orelse {
        t.health -= amount;
        return;
    };
    // Planet::DamageHull (0x4b56c0): what gets past a planet's shields
    // kills a tenth of its damage in population (down to 0); a planet
    // is never destroyed (Planet::DestroyShip only neutralizes it).
    if (x.kind == .planet) {
        t.population = @max(t.population - amount * 0.1, 0);
        return;
    }
    const p = self.hitChances(t, x);
    // A whole number below 100 against engines, life support,
    // weapons, shield generator, sensors and crew in turn; the rest
    // is the hull.
    var r: f32 = @floatFromInt(self.rng.random().uintLessThan(u32, 100));
    var loc: usize = 6;
    for (p[0..6], 0..) |c, i| {
        r -= c;
        if (r < 0) {
            loc = i;
            break;
        }
    }
    switch (loc) {
        0...4 => {
            // Craft::mDamageSystem (0x4c88f0): a destroyed system
            // passes the overflow to the hull and costs its
            // `<system>CrewLoss` percent of the crew, plus one.
            const k = loc;
            if (t.systems[k] <= 0) {
                t.health -= amount;
                return;
            }
            t.systems[k] -= amount;
            if (t.systems[k] <= 0) {
                const over = -t.systems[k];
                t.systems[k] = 0;
                t.offline |= @as(u8, 1) << @intCast(k);
                killCrew(t, x.crew_loss[k] * t.crew * 0.01 + 1);
                t.health -= over;
            }
        },
        // Crew Hit: hullCrewModifier percent of the crew per point.
        5 => killCrew(t, o.hull_crew_modifier * t.crew * amount * 0.01 + @min(amount, 1)),
        // Hull Hit (Craft::DamageHull 0x4c8a80): the hull only.
        else => t.health -= amount,
    }
}

/// The chance in percent of each place a hit lands (engines, life
/// support, weapons, shield generator, sensors, crew, hull):
/// Craft::DistributeSystemHitPercentage (0x4c8490) shares out the
/// `<part>HitPercent` keys among what is left, and
/// DetermineSystemHitProbability (0x4c54f0) mixes in, by
/// cfgFACING_WEIGHT, how near the shooter each part's
/// `<part>TargetHardpoints` are.
pub fn hitChances(self: *const World, t: *const Entity, x: *const types.ObjectType) [7]f32 {
    var p: [7]f32 = @splat(0);
    var present: [5]bool = undefined;
    for (0..5) |k| {
        present[k] = x.subsystems[k] > 0 and t.systems[k] > 0;
        if (present[k]) p[k] = x.hit_percent[k + 1];
    }
    if (x.costs.crew > 0) p[5] = x.hit_percent[6];
    p[6] = x.hit_percent[0];
    var total: f32 = 0;
    for (p) |c| total += c;
    const scale = 100 / @max(total, 1);
    for (&p) |*c| c.* *= scale;
    const w = self.combat_cfg.facing_weight;
    const from = self.hit_from orelse return p;
    const at = self.hardpoint_at orelse return p;
    if (w <= 0) return p;
    // Each target hardpoint weighs 1 / (cfgFACING_CONSTANT + its
    // distance - the nearest one's).
    var dist: [64]f32 = undefined;
    var cat: [64]u8 = undefined;
    var n: usize = 0;
    var dmin: f32 = std.math.inf(f32);
    for (x.target_hardpoints, 0..) |names, c| for (names) |name| {
        if (n == dist.len) break;
        const hp = at(self, t.id, name) orelse continue;
        const d = distance(hp, from);
        dist[n] = d;
        cat[n] = @intCast(c);
        dmin = @min(dmin, d);
        n += 1;
    };
    if (n == 0) return p;
    var share: [7]f32 = @splat(0);
    var sum: f32 = 0;
    for (dist[0..n]) |*d| {
        d.* = 1 / (self.combat_cfg.facing_constant + d.* - dmin);
        sum += d.*;
    }
    for (dist[0..n], cat[0..n]) |d, c| share[c] += d / sum;
    for (&p, share) |*c, sh| c.* = (1 - w) * c.* + w * sh * 100;
    // Craft::mRedistributeDamage (0x4c5270): what falls on a missing
    // or destroyed system, or on a crewless crew, is shared among the
    // rest and the hull.
    var parts: f32 = 1;
    for (present) |b| parts += @floatFromInt(@intFromBool(b));
    const crewed = t.crew > 0;
    if (crewed) parts += 1;
    for (0..5) |k| if (!present[k]) {
        if (parts > 1) {
            const each = p[k] / parts;
            for (0..5) |m| if (present[m]) {
                p[m] += each;
            };
            if (crewed) p[5] += each;
            p[6] += each;
        } else p[6] += p[k];
        p[k] = 0;
    };
    if (!crewed) {
        if (parts > 1) {
            const each = p[5] / parts;
            for (0..5) |m| if (present[m]) {
                p[m] += each;
            };
            p[6] += each;
        } else p[6] += p[5];
        p[5] = 0;
    }
    return p;
}

/// Craft::KillCrew (0x4c8140).
pub fn killCrew(t: *Entity, n: f32) void {
    if (n <= 0 or t.crew <= 0) return;
    t.crew = @max(t.crew - n, 0);
}

/// Destroys `t` (explodes; its officers become available again).
pub fn destroy(self: *World, t: *Entity) void {
    if (!t.alive) return;
    const tt_ = t.object_type;
    {
        t.health = 0;
        t.alive = false;
        t.speed = 0;
        self.clearGoal(t);
        t.attack = null;
        t.destroyed_tick = self.tick;
        // The Admiral's Log: a craft lost, a kill for whoever fired
        // the last hit, and the crew killed with it.
        self.log.lost(self.gpa, t.id, self.tick, self.hit_by);
        strategic.logDeath(self, t);
        if (t.crew > 0) self.log.add(.crew_killed, t.team, t.crew);
        // Its officers become available again (`updateOfficers`).
        _ = tt_;
        self.destroyed.append(self.gpa, t.id) catch {};
    }
}

/// Moves shots towards their targets; hits apply damage on arrival,
/// misses fly on until their life runs out.
pub fn updateShots(self: *World) void {
    self.updateShockwaves();
    var i: usize = 0;
    while (i < self.shots.items.len) {
        const s = &self.shots.items[i];
        s.life -= dt;
        // Artillery (Artillery::Simulate 0x5730f0): straight on at
        // `shotSpeed` to its point, then the explosion there. A shell
        // whose life runs out first just expires (Entity::DoExpire);
        // Artillery::Hit is never called. It has no acceleration or
        // turning (`shotAccel`, `omegaTurn` are not read).
        if (s.aim) |aim| {
            const advance = s.speed * dt;
            const left = dist3(s.position, aim);
            if (left <= advance) {
                if (s.ordnance.blast) |b| self.shockwaves.append(self.gpa, .{ .at = aim, .blast = b, .owner = s.shooter }) catch {};
                _ = self.shots.orderedRemove(i);
                continue;
            }
            if (s.life <= 0) {
                _ = self.shots.orderedRemove(i);
                continue;
            }
            for (0..3) |k| s.position[k] += (aim[k] - s.position[k]) / left * advance;
            i += 1;
            continue;
        }
        const t = self.get(s.target).?;
        const step_len = s.speed * dt;
        const d = dist3(s.position, t.position);
        if (s.hits and t.alive and d <= step_len) {
            self.hit_from = s.position;
            self.hit_by = s.shooter;
            self.applyDamage(t, s.damage, s.ordnance);
            self.hit_from = null;
            self.hit_by = null;
            _ = self.shots.orderedRemove(i);
            continue;
        }
        // A shot already on its way reaches a craft that is dying
        // (its death sequence lasts at most dying_max): Craft::
        // DestroyShip again, which takes 0.5 s off the sequence.
        if (s.hits and !t.alive and t.destroyed_tick > 0 and self.tick - t.destroyed_tick <= dying_max_ticks and d <= step_len) {
            self.dying_hits.append(self.gpa, t.id) catch {};
            _ = self.shots.orderedRemove(i);
            continue;
        }
        if (s.life <= 0) {
            _ = self.shots.orderedRemove(i);
            continue;
        }
        // A hit steers onto its living target; anything else flies
        // straight on until it expires.
        if (s.hits and t.alive and d > 1e-3) {
            for (0..3) |k| s.dir[k] = (t.position[k] - s.position[k]) / d;
        }
        for (0..3) |k| s.position[k] += s.dir[k] * step_len;
        i += 1;
    }
}

/// ShockwaveExplosion::Simulate (0x467340) and AdjustLighting: the
/// ring's radius is 2 x rate x age; each craft (ship or station, alive
/// and not derelict) inside it takes (damage + random x variance) x
/// (1 - distance / radius) x frame time, friend or foe; the wave ends
/// once the radius passes the blast radius.
pub fn updateShockwaves(self: *World) void {
    var i: usize = 0;
    while (i < self.shockwaves.items.len) {
        const w = &self.shockwaves.items[i];
        w.age += dt;
        const r = 2 * w.blast.rate * w.age;
        if (r > 0 and w.blast.damage > 0.1) {
            const o: types.Ordnance = .{
                .damage = w.blast.damage,
                .damage_threshold = w.blast.threshold,
                .shield_crew_modifier = w.blast.shield_crew_modifier,
                .hull_crew_modifier = w.blast.hull_crew_modifier,
            };
            const random = self.rng.random();
            for (self.entities.items) |*e| {
                if (!e.targetable() or e.crewless() or craftClass(e) == null) continue;
                const f = 1 - dist3(e.position, w.at) / r;
                if (f < 0) continue;
                self.hit_from = w.at;
                self.hit_by = w.owner;
                self.applyDamage(e, (w.blast.damage + random.float(f32) * w.blast.variance) * f * dt, o);
                self.hit_from = null;
                self.hit_by = null;
            }
        }
        if (r > w.blast.radius) {
            _ = self.shockwaves.orderedRemove(i);
            continue;
        }
        i += 1;
    }
}
