//! Repair: yards and starbases, docking and repair queues, mending. World's
//! methods for this live here; World (world.zig) names each, so they are
//! called as world.method() as before.

const std = @import("std");
const world = @import("world.zig");
const World = world.World;
const fmath = @import("fmath.zig");
const economy = @import("economy.zig");
const AnimPlay = world.AnimPlay;
const Entity = world.Entity;
const dry_dock_crew = world.dry_dock_crew;
const dry_dock_hull = world.dry_dock_hull;
const dry_dock_systems = world.dry_dock_systems;
const dt = world.dt;
const repair_look_interval = world.repair_look_interval;
const repair_reach = world.repair_reach;
const tick_rate = world.tick_rate;
const RepairDock = World.RepairDock;
const dist3 = World.dist3;
const distance = World.distance;
const maxCrew = World.maxCrew;
const nearest = World.nearest;
const queueSpeed = World.queueSpeed;
const radiusOf = World.radiusOf;
const shieldFraction = World.shieldFraction;
const shipRadius = World.shipRadius;

/// Repair: go to the nearest own or allied repair facility, dock when
/// it is free and be repaired until whole.
pub fn orderRepair(self: *World, id: u32) void {
    const e = self.get(id) orelse return;
    const t = e.object_type orelse return;
    if (!e.alive or !e.movement.canMove() or !t.can_repair or e.priority_repair) return;
    const f = self.nearestFacility(e) orelse return;
    self.startDuty(e, .repair);
    e.duty_target = f.id;
    e.dock_stage = 0;
}

/// Priority repair (superRepair.odf, GET_SUPER_REPAIR, AiCommand 0x35):
/// a repair trip during which the ship takes no other orders
/// (CraftProcess::IAmBusy is true for it) until it is whole.
pub fn orderPriorityRepair(self: *World, id: u32) void {
    self.orderRepair(id);
    const e = self.get(id) orelse return;
    if (e.duty == .repair) e.priority_repair = true;
}

/// A repair ship mends `target_id`.
pub fn orderMend(self: *World, id: u32, target_id: u32) void {
    if (self.orderLocked(id)) return;
    const e = self.get(id) orelse return;
    const t = e.object_type orelse return;
    const g = self.get(target_id) orelse return;
    if (!e.alive or !g.alive or t.repair_rate <= 0 or id == target_id) return;
    self.startDuty(e, .mend);
    e.duty_target = target_id;
}

/// Whether repair ship `e` can work on `g` (RepairShip::CanRepair
/// 0x4b92c0): another craft, its own team's or an ally's, that needs it.
pub fn canMend(self: *const World, e: *const Entity, g: *const Entity) bool {
    const t = e.object_type orelse return false;
    return t.repair_rate > 0 and e.alive and e.complete() and e.id != g.id and needsRepair(g) and friends(self, e.team, g.team);
}

/// Whether `e` is repairing its target now: within its repair beam's
/// range between the hulls (RepairShipProcess::mRepairing 0x43f8a6).
/// The target's id, else null.
pub fn mending(self: *const World, e: *const Entity) ?u32 {
    if (e.duty != .mend) return null;
    const g = self.getConst(e.duty_target) orelse return null;
    if (!canMend(self, e, g)) return null;
    const beam: f32 = if (e.object_type.?.mine_beam) |mb| mb.range else 0;
    const gap = distance(e.position, g.position) - radiusOf(e) - radiusOf(g);
    return if (gap <= @max(beam, repair_reach)) g.id else null;
}

pub fn friends(self: *const World, a: i32, b: i32) bool {
    if (a == b) return true;
    if (a <= 0 or b <= 0 or a >= economy.max_teams or b >= economy.max_teams) return false;
    return self.allied[@intCast(a)][@intCast(b)];
}

/// Shipyard::GetFastestRepairFacility (0x4bba50): of the team's own
/// repair facilities (not allies'), the one reached and free soonest:
/// the distance between their edges over the ship's speed, plus 5 s for
/// every ship already in its repair queue.
pub fn nearestFacility(self: *World, e: *const Entity) ?*Entity {
    var best: ?*Entity = null;
    var best_cost: f32 = 1e30;
    const speed = @max(self.impulseOf(e), 1);
    for (self.entities.items) |*o| {
        if (!o.alive or !o.complete() or o.id == e.id or o.team != e.team) continue;
        const ot = o.object_type orelse continue;
        if (!ot.repair_facility) continue;
        var queued: f32 = 0;
        for (self.entities.items) |*q| {
            if (q.alive and q.id != e.id and q.duty == .repair and q.duty_target == o.id) queued += 1;
        }
        const cost = (distance(e.position, o.position) - radiusOf(e) - radiusOf(o)) / speed + queued * 5;
        if (cost < best_cost) {
            best = o;
            best_cost = cost;
        }
    }
    return best;
}

/// Whether `e` lacks hull, subsystems or crew a dock could restore.
pub fn needsRepair(e: *const Entity) bool {
    const t = e.object_type orelse return false;
    if (!t.can_repair or !e.alive or !e.complete()) return false;
    if (e.health < t.max_health) return true;
    for (e.systems, t.subsystems) |s, max| if (s < max) return true;
    return false;
}

/// One tick of dry-dock repair at `factor` times the dock rates; crew
/// comes from the team. True when nothing is left to repair.
pub fn dryDock(self: *World, e: *Entity, factor: f32) bool {
    if (e.object_type == null) return true;
    patchUp(e, factor);
    var crew_left = false;
    if (self.teamResources(e.team)) |team| {
        const take = @min(dry_dock_crew * factor * dt, team.crew, @max(maxCrew(e) - e.crew, 0));
        team.crew -= take;
        e.crew += take;
        crew_left = e.crew < maxCrew(e) and team.crew > 0;
    }
    return !needsRepair(e) and !crew_left;
}

/// Hull and subsystems at `factor` times the dock rates.
fn patchUp(e: *Entity, factor: f32) void {
    const t = e.object_type orelse return;
    e.health = @min(e.health + dry_dock_hull * factor * dt, t.max_health);
    for (&e.systems, t.subsystems) |*s, max| s.* = @min(s.* + dry_dock_systems * factor * dt, max);
}

pub fn repairDock(self: *const World, f: *const Entity) RepairDock {
    const ft = f.object_type orelse return self.dockAt(f, "");
    return self.dockAt(f, ft.repair_hardpoint);
}

/// A freighter dock (ResourceTransferInterface::Init 0x4d6aa0): a
/// MiningQueueManager at the docking hardpoint, facing along its +z.
pub fn unloadDock(self: *const World, f: *const Entity) RepairDock {
    const ft = f.object_type orelse return self.dockAt(f, "");
    return self.dockAt(f, ft.docking_hardpoint orelse if (ft.kind == .starbase) ft.build_hardpoint else "dock");
}

/// An oriented queue at hardpoint `name` of `f` (without the node, a
/// point 1.5 radii out in front, facing the station's way).
pub fn dockAt(self: *const World, f: *const Entity, name: []const u8) RepairDock {
    var dir: [3]f32 = .{ fmath.sin(f.heading), 0, fmath.cos(f.heading) };
    const r = radiusOf(f);
    var at: [3]f32 = .{ f.position[0] + dir[0] * r * 1.5, f.position[1], f.position[2] + dir[2] * r * 1.5 };
    if (name.len > 0) if (self.hardpoint_at) |h| if (h(self, f.id, name)) |p| {
        at = p;
        if (self.hardpoint_dir) |hd| if (hd(self, f.id, name)) |d| {
            dir = d;
        };
    };
    var entry = at;
    var n: usize = 0;
    while (dist3(entry, f.position) < r and n < 400) : (n += 1) {
        for (0..3) |k| entry[k] -= dir[k] * 25;
    }
    return .{ .at = at, .dir = dir, .entry = entry };
}

/// The ships in `f`'s repair line ahead of `e` (those that joined
/// before it), and the room they take: twice their radius each
/// (OrientedQueueManager::add 0x539210). With `e` not in line yet,
/// all of them.
pub fn repairLineAhead(self: *const World, f: *const Entity, e: *const Entity) struct { count: usize, room: f32 } {
    var count: usize = 0;
    var room: f32 = 0;
    for (self.entities.items) |*o| {
        if (!o.alive or o.id == e.id or o.dock_stage == 0 or !inLine(o, f.id, e.duty == .repair)) continue;
        const before = e.dock_stage == 0 or o.repair_since < e.repair_since or (o.repair_since == e.repair_since and o.id < e.id);
        if (before) {
            count += 1;
            room += 2 * shipRadius(o);
        }
    }
    return .{ .count = count, .room = room };
}

/// Whether `o` is in `f`'s repair line (`repair`) or its unloading
/// line (a freighter docking at it).
pub fn inLine(o: *const Entity, f: u32, repair: bool) bool {
    if (o.duty == .repair) return repair and o.duty_target == f;
    // Freighters unloading, and cargo ships docking to trade.
    const trading = o.trade_leg != .off and o.dock_stage > 0;
    return !repair and o.dock == f and (o.mine_state == .to_dock or o.mine_state == .unloading or trading);
}

/// Entity::SetAnimationFlags + TriggerAnimation: plays `mode` from now.
pub fn playAnim(self: *const World, e: *Entity, mode: @FieldType(AnimPlay, "mode")) void {
    e.anim = .{ .mode = mode, .since = self.tick };
}

pub fn repairDockAnim(self: *const World, f: *Entity, docked: bool) void {
    const t = f.object_type orelse return;
    if (t.repair_animation) self.playAnim(f, if (docked) .once else .back);
}

/// Shipyard::Simulate (0x4bb6e0), with `buildAnimation`: busy building,
/// the animation plays backward; idle with nothing leaving, forward;
/// each only when it changes.
pub fn updateYardAnim(self: *World, e: *Entity) void {
    const t = e.object_type orelse return;
    if (!t.build_animation or !e.complete()) return;
    if (e.queue[0] != null) {
        if (e.anim.mode != .back) self.playAnim(e, .back);
        return;
    }
    for (self.entities.items) |*o| if (o.alive and o.exit_from == e.id) return;
    if (e.anim.mode != .once) self.playAnim(e, .once);
}

/// Stage 2 of an oriented queue: up the line, straight on, to the
/// ship's place; the ship at the head goes on into the queue's own
/// position (the dock hardpoint, inside the station: Simulate's
/// stage 2 slides it forward to it), facing the way in. True once it
/// is there.
pub fn slideInLine(self: *const World, f: *const Entity, d: RepairDock, e: *Entity) bool {
    const head = self.repairLineAhead(f, e).count == 0;
    const spot = if (head) d.at else self.repairQueueSpot(f, d, e);
    const dir = if (head) d.dir else repairLineDir(f, d);
    var to: [3]f32 = undefined;
    for (0..3) |k| to[k] = spot[k] - e.position[k];
    const left = @sqrt(to[0] * to[0] + to[1] * to[1] + to[2] * to[2]);
    const pace = queueSpeed(e) * dt;
    if (left > 0.5) {
        const move = @min(left, pace);
        for (0..3) |k| e.position[k] += to[k] / left * move;
        if (to[0] * to[0] + to[2] * to[2] > 1) e.heading = fmath.atan2(to[0], to[2]);
        e.speed = move / dt;
        return false;
    }
    e.position = spot;
    e.heading = fmath.atan2(dir[0], dir[2]);
    e.speed = 0;
    return head;
}

/// Out of a dock through its output queue (OutputQueueManager):
/// straight on, the dock's way, at 2.5 x the ship's speed until 1.1 x
/// both radii past the dock point.
pub fn leaveDock(f: *const Entity, d: RepairDock, e: *Entity) void {
    const dir = d.dir;
    e.dock_stage = 0;
    e.exit_from = f.id;
    e.exit_dir = dir;
    const reach = 1.1 * (radiusOf(e) + radiusOf(f));
    for (0..3) |k| e.exit_point[k] = d.at[k] + dir[k] * reach;
    e.exit_goal = null;
}

/// Which way the line runs back from the entry point: straight
/// against the way in (OrientedQueueManager; the facility's
/// `repairSide` moves the ships sideways instead, repairSideOffset).
pub fn repairLineBack(f: *const Entity, d: RepairDock) [3]f32 {
    _ = f;
    const q: [3]f32 = .{ -d.dir[0], 0, -d.dir[2] };
    const ql = @max(@sqrt(q[0] * q[0] + q[2] * q[2]), 1e-3);
    return .{ q[0] / ql, 0, q[2] / ql };
}

/// OrientedQueueManager::mGetObjectSpaceCraftOffset (0x539680): with
/// `repairSide` bit 2 a waiting ship moves by its bounding box's min x
/// along (-dir.z, 0, dir.x), with bit 1 by its max x; ours by its
/// radius, to the left or the right of the way in.
pub fn repairSideOffset(f: *const Entity, d: RepairDock, e: *const Entity) [3]f32 {
    const side = if (f.object_type) |ft| ft.repair_side else 0;
    const dl = @max(@sqrt(d.dir[0] * d.dir[0] + d.dir[2] * d.dir[2]), 1e-3);
    const v: [3]f32 = .{ -d.dir[2] / dl, 0, d.dir[0] / dl };
    const k: f32 = if (side & 2 != 0) -shipRadius(e) else if (side & 1 != 0) shipRadius(e) else 0;
    return .{ v[0] * k, 0, v[2] * k };
}

/// `e`'s place in line: the entry point, back by the room the ships
/// ahead and it take, clear of the facility.
pub fn repairQueueSpot(self: *const World, f: *const Entity, d: RepairDock, e: *const Entity) [3]f32 {
    const ahead = self.repairLineAhead(f, e);
    const q = repairLineBack(f, d);
    const back = ahead.room + 2 * shipRadius(e);
    const off = repairSideOffset(f, d, e);
    var spot: [3]f32 = .{ d.entry[0] + q[0] * back + off[0], d.entry[1], d.entry[2] + q[2] * back + off[2] };
    const clear = radiusOf(f) + shipRadius(e);
    const dx = spot[0] - f.position[0];
    const dz = spot[2] - f.position[2];
    const dd = @sqrt(dx * dx + dz * dz);
    if (dd < clear and dd > 1e-3 and ahead.count > 0) {
        spot[0] = f.position[0] + dx / dd * clear;
        spot[2] = f.position[2] + dz / dd * clear;
    }
    return spot;
}

/// The way along the line toward its head (the facing in line).
pub fn repairLineDir(f: *const Entity, d: RepairDock) [3]f32 {
    const q = repairLineBack(f, d);
    return .{ -q[0], -q[1], -q[2] };
}

/// Cubic3DSplineSegment::SetHermiteCoefficients (0x5323f0) and
/// Evaluate / Derivative / SecondDerivative: p0, t0, p1, t1.
pub fn hermite(s: [4][3]f32, t: f32) struct { p: [3]f32, d: [3]f32, dd: [3]f32 } {
    var p: [3]f32 = undefined;
    var d: [3]f32 = undefined;
    var dd: [3]f32 = undefined;
    for (0..3) |k| {
        const c0 = s[0][k];
        const c1 = s[1][k];
        const c2 = 3 * (s[2][k] - s[0][k]) - 2 * s[1][k] - s[3][k];
        const c3 = 2 * (s[0][k] - s[2][k]) + s[1][k] + s[3][k];
        p[k] = c0 + t * (c1 + t * (c2 + t * c3));
        d[k] = c1 + t * (2 * c2 + t * 3 * c3);
        dd[k] = 2 * c2 + 6 * c3 * t;
    }
    return .{ .p = p, .d = d, .dd = dd };
}

/// OrientedQueueManager::SetSplineCoeff: from the ship's place along
/// its heading to `to` along `dir`, the tangents 0.4 x the distance.
pub fn startSpline(e: *Entity, to: [3]f32, dir: [3]f32) void {
    const l = 0.4 * dist3(e.position, to);
    const fwd: [3]f32 = .{ fmath.sin(e.heading), 0, fmath.cos(e.heading) };
    e.spline = .{ e.position, .{ fwd[0] * l, fwd[1] * l, fwd[2] * l }, to, .{ dir[0] * l, dir[1] * l, dir[2] * l } };
    e.spline_t = 0;
}

/// OrientedQueueManager::Simulate (0x53b180), stage 1: along the
/// curve no faster than 2.5 x the ship's speed and turning no faster
/// than 0.72 radians a second, facing along it. True at its end.
pub fn followSpline(e: *Entity) bool {
    const h = hermite(e.spline, e.spline_t);
    const tl = @sqrt(h.d[0] * h.d[0] + h.d[1] * h.d[1] + h.d[2] * h.d[2]);
    if (tl < 1e-4) {
        e.spline_t = 1;
    } else {
        var dstep = queueSpeed(e) * dt / tl;
        const cx = h.d[1] * h.dd[2] - h.d[2] * h.dd[1];
        const cy = h.d[2] * h.dd[0] - h.d[0] * h.dd[2];
        const cz = h.d[0] * h.dd[1] - h.d[1] * h.dd[0];
        const bend = @sqrt(cx * cx + cy * cy + cz * cz);
        if (bend > 1e-6) dstep = @min(dstep, 0.72 * dt * tl * tl / bend);
        e.spline_t = @min(e.spline_t + dstep, 1);
    }
    const at = hermite(e.spline, e.spline_t);
    e.position = at.p;
    if (at.d[0] * at.d[0] + at.d[2] * at.d[2] > 1e-8) e.heading = fmath.atan2(at.d[0], at.d[2]);
    e.speed = queueSpeed(e);
    return e.spline_t >= 1;
}

/// RepairQueueManager: a ship coming for repair goes near the end of
/// the facility's line, then along a curve into its place in it
/// (stage 1), facing the head of the line. In line (stage 2) it moves
/// up straight on as places ahead free up; the ship at the head is
/// repaired there (RepairQueueManager::Activate, DryDockRepairShip),
/// then leaves through the repair output queue: straight on at 2.5 x
/// its speed until 1.1 x both radii past the repair point.
pub fn updateRepair(self: *World, e: *Entity) void {
    const f = self.get(e.duty_target) orelse {
        e.duty = .none;
        e.dock_stage = 0;
        return;
    };
    if (!f.alive or !self.friends(e.team, f.team)) {
        if (f.repair_dock == e.id) f.repair_dock = 0;
        e.duty = .none;
        e.dock_stage = 0;
        return;
    }
    const d = self.repairDock(f);
    switch (e.dock_stage) {
        0 => {
            const spot = self.repairQueueSpot(f, d, e);
            const near = @max(4 * shipRadius(e), 150);
            if (distance(e.position, spot) > near) {
                if (e.goal == null or distance(e.goal.?, spot) > 30) {
                    // CraftProcess::Repair goes at warp where that is
                    // faster (the movement decides, as for an Alt move).
                    e.warp_ordered = true;
                    self.setGoal(e, spot);
                    e.self_goal = true;
                }
                return;
            }
            self.clearGoal(e);
            e.repair_since = self.tick;
            e.dock_stage = 1;
            startSpline(e, spot, repairLineDir(f, d));
        },
        1 => {
            if (followSpline(e)) e.dock_stage = 2;
        },
        else => {
            if (!self.slideInLine(f, d, e)) return;
            // At the head of the line: repaired here
            // (Shipyard::SetRepairDock 0x4bb8a0 plays the dock open).
            if (f.repair_dock != e.id) self.repairDockAnim(f, true);
            f.repair_dock = e.id;
            if (self.dryDock(e, 1)) {
                f.repair_dock = 0;
                self.repairDockAnim(f, false);
                e.duty = .none;
                // Out through the repair output queue.
                leaveDock(f, d, e);
            }
        },
    }
}

/// RepairShipProcess::mRepairing (0x43f710): closes in to 50 between the
/// hulls, repairing from its beam's range on. RepairShip::Simulate
/// (0x4b9430) calls DryDockRepairShip with a crew rate of 0: a repair
/// ship brings no crew.
pub fn updateMend(self: *World, e: *Entity) void {
    const t = e.object_type orelse return;
    const g = self.get(e.duty_target) orelse {
        e.duty = .none;
        return;
    };
    if (!g.alive or !needsRepair(g) or !self.friends(e.team, g.team)) {
        e.duty = .none;
        return;
    }
    if (mending(self, e) != null) {
        patchUp(g, t.repair_rate);
        if (!needsRepair(g)) {
            e.duty = .none;
            if (e.goal != null and e.self_goal) self.clearGoal(e);
            e.speed = 0;
            return;
        }
    }
    const reach = repair_reach + radiusOf(e) + radiusOf(g);
    if (distance(e.position, g.position) > reach) {
        if (e.goal == null or distance(e.goal.?, g.position) > 60) {
            self.setGoal(e, g.position);
            e.self_goal = true;
        }
        return;
    }
    if (e.goal != null and e.self_goal) {
        self.clearGoal(e);
        e.speed = 0;
    }
}

/// Idle repair ships look for allies in sensor range that need repair;
/// computer players send badly damaged ships to a dock.
pub fn updateRepairWork(self: *World, e: *Entity) void {
    const t = e.object_type orelse return;
    if (e.duty != .none or e.attack_ordered) return;
    if (t.repair_rate > 0 and e.goal == null) {
        e.repair_look -= dt;
        if (e.repair_look > 0) return;
        e.repair_look = repair_look_interval;
        var best: ?*Entity = null;
        var best_d: f32 = @max(self.scanRange(e), 500);
        for (self.entities.items) |*o| {
            if (o.id == e.id or !self.friends(e.team, o.team) or !needsRepair(o)) continue;
            const d = distance(e.position, o.position);
            if (d < best_d) {
                best = o;
                best_d = d;
            }
        }
        if (best) |b| {
            e.duty = .mend;
            e.duty_target = b.id;
        }
        return;
    }
    if (e.team < 0 or e.team >= economy.max_teams or self.ai[@intCast(e.team)] == null) return;
    if (!e.movement.canMove() or !t.can_repair or t.max_health <= 0) return;
    // The game asks only from Stop and Attack: a ship carrying out a move
    // order (a script's Goto, say) keeps going.
    if (e.goal != null and !e.self_goal) return;
    if (self.aiShouldRepair(e)) self.orderRepair(e.id);
}

/// CraftProcess::mAIShouldRepair (0x438060): a computer player's ship
/// goes for repair (if the team has a repair facility) when its shield
/// fraction is below the race's `retreatStrength`, or its crew
/// fraction below a race ratio while the team has 100 crew to give. In
/// a fight (AIPossibleRetreat 0x437fe0, from Attack) the shields count
/// only while it was hit in the last second and the ratio is
/// `crewRetreatRatio`; idle (AIPossibleIdleRepair 0x438010, from Stop)
/// the ratio is `crewRedStatus`. Hull damage alone never sends it.
pub fn aiShouldRepair(self: *World, e: *const Entity) bool {
    if (e.beaming) return false;
    const rc = self.race_crew[@intCast(e.team)];
    const fighting = e.attack != null;
    // GetShields; with the shield generator down the check passes
    // (Craft +0x200 stands in).
    const shields_low = !e.disabled(.shield_generator) and shieldFraction(e) < rc.retreat_shields;
    const hit_lately = self.tick - e.last_hit_tick <= tick_rate;
    if (shields_low and (!fighting or hit_lately)) return true;
    const full = maxCrew(e);
    const crew_frac = if (full > 0) @min(e.crew / full, 1) else 1;
    const ratio = if (fighting) rc.retreat else rc.red;
    const team_crew = if (self.teamResources(e.team)) |r| r.crew else 0;
    return crew_frac < ratio and team_crew >= 100;
}
