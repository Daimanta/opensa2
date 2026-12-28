//! Wormholes: linking and travelling through them. World's methods for this
//! live here; World (world.zig) names each, so they are called as
//! world.method() as before.

const std = @import("std");
const world = @import("world.zig");
const World = world.World;
const fmath = @import("fmath.zig");
const economy = @import("economy.zig");
const nav = @import("nav.zig");
const Entity = world.Entity;
const dt = world.dt;
const dist3 = World.dist3;
const distance = World.distance;
const hermite = World.hermite;
const radiusOf = World.radiusOf;

/// Links two wormholes both ways (the map's partner handles, or the
/// scripts' LinkWormholes).
pub fn linkWormholes(self: *World, a: u32, b: u32) void {
    const wa = self.get(a) orelse return;
    const wb = self.get(b) orelse return;
    wa.wormhole_partner = b;
    wb.wormhole_partner = a;
}

/// Wormhole::CanCraftGoThrough (0x4a7750): a working, crewed craft of
/// the wormhole's team, if it has one.
pub fn mayGoThrough(w: *const Entity, e: *const Entity) bool {
    if (e.crewless()) return false;
    return w.wormhole_team < 0 or w.wormhole_team == e.team;
}

/// ScriptInterface::SetWormholeTeam: only `team` may go through (-1:
/// anyone).
pub fn setWormholeTeam(self: *World, id: u32, team: i32) void {
    if (self.get(id)) |w| if (isWormhole(w)) {
        w.wormhole_team = team;
    };
}

pub fn isWormhole(e: *const Entity) bool {
    return if (e.object_type) |t| t.kind == .wormhole else false;
}

/// Through a wormhole: fly to its mouth, wait for it to open, come out
/// at its partner.
pub fn orderWormhole(self: *World, id: u32, wormhole_id: u32) void {
    if (self.orderLocked(id)) return;
    const e = self.get(id) orelse return;
    const w = self.get(wormhole_id) orelse return;
    if (!e.alive or !e.movement.canMove() or !isWormhole(w) or w.wormhole_partner == 0) return;
    if (!mayGoThrough(w, e)) return;
    self.startDuty(e, .wormhole);
    e.duty_target = wormhole_id;
}

/// `dock_stage` of a ship put inside a wormhole, and of one coming out
/// of the wormhole it was put into.
pub const stuffed_stage: u8 = 3;
const emerging_stage: u8 = 4;

/// Wormhole::StuffCraft (0x4a6d90, the scripts' StuffIntoWormhole): puts
/// a ship straight inside `wormhole_id`, off the map, and opens it; the
/// ship comes out of that same mouth.
pub fn stuffIntoWormhole(self: *World, id: u32, wormhole_id: u32) void {
    const w = self.get(wormhole_id) orelse return;
    const e = self.get(id) orelse return;
    if (!e.alive or !w.alive or !isWormhole(w) or id == wormhole_id) return;
    self.startDuty(e, .wormhole);
    e.duty_target = wormhole_id;
    e.dock_stage = stuffed_stage;
    e.repair_since = self.tick;
    e.after_wormhole = null;
    e.force_onto_map = false;
    e.position = .{ -10000, 0, -10000 };
    e.post = null;
    e.speed = 0;
    openMouth(w);
    if (self.get(w.wormhole_partner)) |p| openMouth(p);
}

/// A move order for a ship a script put inside a wormhole: kept until it
/// is out. False for any other ship.
pub fn moveAfterWormhole(self: *World, id: u32, target: [3]f32) bool {
    const e = self.get(id) orelse return false;
    if (e.duty != .wormhole or e.dock_stage < stuffed_stage) return false;
    e.after_wormhole = target;
    return true;
}

/// A mouth shrinks away over its AnimationTime and is then gone
/// (Wormhole +0x1bd). It leads nowhere from now on.
fn collapse(w: *Entity) void {
    w.wormhole_partner = 0;
    if (w.wormhole_state == .collapsing) return;
    w.wormhole_state = .collapsing;
    w.wormhole_timer = if (w.object_type) |t| t.wormhole_time else 2;
}

/// Starts opening a mouth that is not open yet, and keeps it open.
fn openMouth(w: *Entity) void {
    w.wormhole_idle = 0;
    if (w.wormhole_state == .closed or w.wormhole_state == .closing) {
        w.wormhole_state = .opening;
        w.wormhole_timer = if (w.object_type) |t| t.wormhole_time else 2;
    }
}

/// Whether a stuffed ship may come out of `w` now: Wormhole::
/// mSimulateOpenWormhole (0x4a7440) lets out one at a time, in the order
/// they were put in, while nothing goes through either mouth.
fn mayEmerge(self: *const World, e: *const Entity, w: *const Entity) bool {
    for (self.entities.items) |*o| {
        if (!o.alive or o.id == e.id or o.duty != .wormhole) continue;
        if (o.duty_target != w.id and (w.wormhole_partner == 0 or o.duty_target != w.wormhole_partner)) continue;
        if (o.dock_stage == stuffed_stage) {
            if (o.duty_target != w.id) continue;
            if (o.repair_since < e.repair_since or (o.repair_since == e.repair_since and o.id < e.id)) return false;
        } else if (o.dock_stage != 0) return false;
    }
    return true;
}

/// WormholeExitQueueManager::SetSplineCoeff (0x539ec0): out of the
/// mouth's centre straight ahead, twice both radii (the wormhole's no
/// more than its ScaleEffectRange).
fn emergeFrom(e: *Entity, w: *const Entity) void {
    const reach = @min(radiusOf(w), w.object_type.?.wormhole_scale_range);
    const fwd: [3]f32 = .{ fmath.sin(e.heading), 0, fmath.cos(e.heading) };
    const out = 2 * (reach + radiusOf(e));
    const to: [3]f32 = .{ w.position[0] + fwd[0] * out, w.position[1], w.position[2] + fwd[2] * out };
    e.position = w.position;
    wormholeSpline(e, w.position, fwd, to, fwd);
}

/// The wormhole mouth whose pair makes the cheapest route to `goal`,
/// if that beats going directly: cost to the mouth, plus
/// WORMHOLE_PATHING_COST, plus cost from the partner to the goal.
pub fn wormholeRoute(self: *World, e: *const Entity, goal: [3]f32) ?u32 {
    if (!self.path_planning) return null;
    if (e.team >= 0 and e.team < economy.max_teams and !self.wormhole_travel[@intCast(e.team)]) return null;
    const grid = if (self.nav_grid) |*g| g else return null;
    var any = false;
    for (self.entities.items) |*w| if (w.alive and isWormhole(w) and w.wormhole_partner != 0) {
        any = true;
        break;
    };
    if (!any) return null;
    const move: nav.Move = .{
        .impulse = self.impulseOf(e),
        .warp = if (self.mayWarp(e) and e.movement.warp_speed > self.impulseOf(e)) e.movement.warp_speed else 0,
    };
    const direct = (grid.routeCost(self.gpa, e.position, goal, move) catch return null) orelse std.math.inf(f32);
    var best: ?u32 = null;
    var best_cost = direct;
    for (self.entities.items) |*w| {
        if (!w.alive or !isWormhole(w) or w.wormhole_partner == 0) continue;
        if (!mayGoThrough(w, e)) continue;
        const exit = self.getConst(w.wormhole_partner) orelse continue;
        if (!exit.alive) continue;
        const to_mouth = (grid.routeCost(self.gpa, e.position, w.position, move) catch continue) orelse continue;
        if (to_mouth + self.path_cfg.wormhole_cost >= best_cost) continue;
        const from_exit = (grid.routeCost(self.gpa, exit.position, goal, move) catch continue) orelse continue;
        const c = to_mouth + self.path_cfg.wormhole_cost + from_exit;
        if (c < best_cost) {
            best_cost = c;
            best = w.id;
        }
    }
    return best;
}

/// WormholeQueueManager::GetEntryLocation (0x53aa10): where a ship
/// waits for the mouth to open, twice both radii out from its centre
/// towards the ship, at half the ship's height above it; the ship's
/// own place if it is already that close.
pub fn wormholeEntry(w: *const Entity, e: *const Entity) [3]f32 {
    const reach = 2 * (radiusOf(w) + radiusOf(e));
    const d: [3]f32 = .{ e.position[0] - w.position[0], e.position[1] - w.position[1], e.position[2] - w.position[2] };
    const len = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
    if (len < reach) return e.position;
    return .{ w.position[0] + d[0] / len * reach, w.position[1] + d[1] / len * reach * 0.5, w.position[2] + d[2] / len * reach };
}

/// A Hermite curve from `from` (heading `dir0`) to `to` (heading
/// `dir1`), tangents half the distance (WormholeQueueManager::
/// SetSplineCoeff 0x539cb0).
pub fn wormholeSpline(e: *Entity, from: [3]f32, dir0: [3]f32, to: [3]f32, dir1: [3]f32) void {
    const l = 0.5 * dist3(from, to);
    e.spline = .{ from, .{ dir0[0] * l, dir0[1] * l, dir0[2] * l }, to, .{ dir1[0] * l, dir1[1] * l, dir1[2] * l } };
    e.spline_t = 0;
}

/// WormholeQueueManager::Simulate (0x53ac80): along the curve, faster
/// and stretched near the mouth's centre: within the range the factor
/// is d^2 (1 - max) / range^2 + max (WormholeClass +0x20c..+0x21c).
/// True at the curve's end.
pub fn followWormhole(e: *Entity, w: *const Entity) bool {
    const t = w.object_type.?;
    const d2 = blk: {
        var s: f32 = 0;
        for (0..3) |k| s += (e.position[k] - w.position[k]) * (e.position[k] - w.position[k]);
        break :blk s;
    };
    const sr = t.wormhole_speed_range;
    const fast = if (d2 < sr * sr) d2 * (1 - t.wormhole_max_speed) / (sr * sr) + t.wormhole_max_speed else 1;
    const cr = t.wormhole_scale_range;
    e.stretch = if (d2 < cr * cr) d2 * (1 - t.wormhole_max_scale) / (cr * cr) + t.wormhole_max_scale else 1;
    const h = hermite(e.spline, e.spline_t);
    const tl = @sqrt(h.d[0] * h.d[0] + h.d[1] * h.d[1] + h.d[2] * h.d[2]);
    const speed = @max(e.movement.max_speed, 4) * fast;
    e.spline_t = if (tl < 1e-4) 1 else @min(e.spline_t + speed * dt / tl, 1);
    const at = hermite(e.spline, e.spline_t);
    e.position = at.p;
    if (at.d[0] * at.d[0] + at.d[2] * at.d[2] > 1e-8) e.heading = fmath.atan2(at.d[0], at.d[2]);
    e.speed = speed;
    return e.spline_t >= 1;
}

/// Through a wormhole (WormholeQueueManager, WormholeExitQueueManager):
/// to the entry point (stage 0), wait for the mouth to open, along a
/// curve into its centre (stage 1), out of the partner's centre along
/// a curve the same way on (stage 2). Ships a script put inside wait in
/// line (`stuffed_stage`) and come out of the same mouth
/// (`emerging_stage`).
pub fn updateWormholeTrip(self: *World, e: *Entity) void {
    const w = self.get(e.duty_target) orelse {
        e.duty = .none;
        e.dock_stage = 0;
        e.stretch = 1;
        return;
    };
    // It collapsed under the ship: out where it was, if still inside.
    if (!w.alive or w.wormhole_state == .collapsing) {
        if (e.dock_stage == stuffed_stage) {
            e.position = w.position;
            e.force_onto_map = true;
        }
        self.clearGoal(e);
        e.duty = .none;
        e.dock_stage = 0;
        e.stretch = 1;
        return;
    }
    const exit = if (e.dock_stage >= stuffed_stage) w else self.get(w.wormhole_partner) orelse {
        e.duty = .none;
        e.dock_stage = 0;
        e.stretch = 1;
        return;
    };
    switch (e.dock_stage) {
        0 => {
            const entry = wormholeEntry(w, e);
            if (distance(e.position, entry) > 20) {
                if (e.goal == null or distance(e.goal.?, entry) > 30) {
                    self.setGoal(e, entry);
                    e.self_goal = true;
                }
                return;
            }
            if (e.goal != null) self.clearGoal(e);
            e.speed = 0;
            // Ask it to open; go in once it is open.
            w.wormhole_idle = 0;
            if (w.wormhole_state == .closed or w.wormhole_state == .closing) {
                w.wormhole_state = .opening;
                w.wormhole_timer = if (w.object_type) |t| t.wormhole_time else 2;
                return;
            }
            if (w.wormhole_state != .open) return;
            // Wormhole::StuffCraft: into the mouth.
            const fwd: [3]f32 = .{ fmath.sin(e.heading), 0, fmath.cos(e.heading) };
            var in: [3]f32 = .{ w.position[0] - e.position[0], w.position[1] - e.position[1], w.position[2] - e.position[2] };
            const l = @max(@sqrt(in[0] * in[0] + in[1] * in[1] + in[2] * in[2]), 1e-3);
            for (&in) |*c| c.* /= l;
            wormholeSpline(e, e.position, fwd, w.position, in);
            e.dock_stage = 1;
        },
        1 => {
            w.wormhole_idle = 0;
            if (!followWormhole(e, w)) return;
            // Wormhole::TransportCraft (0x4a7160): with
            // m_deleteOnTransport set the craft is removed instead.
            if (w.wormhole_delete) {
                e.alive = false;
                return;
            }
            // Out of the partner's centre, the way it was going.
            emergeFrom(e, exit);
            e.dock_stage = 2;
            e.post = null;
            self.transits.append(self.gpa, .{ .ship = e.id, .entry = w.id, .exit = exit.id }) catch {};
            exit.wormhole_idle = 0;
            if (exit.wormhole_state == .closed) exit.wormhole_state = .open;
        },
        stuffed_stage => {
            openMouth(w);
            if (self.get(w.wormhole_partner)) |p| openMouth(p);
            if (w.wormhole_state != .open or !mayEmerge(self, e, w)) return;
            emergeFrom(e, w);
            e.force_onto_map = true;
            e.dock_stage = emerging_stage;
            const entry = if (w.wormhole_partner != 0) w.wormhole_partner else w.id;
            self.transits.append(self.gpa, .{ .ship = e.id, .entry = entry, .exit = w.id }) catch {};
        },
        else => {
            exit.wormhole_idle = 0;
            if (!followWormhole(e, exit)) return;
            e.stretch = 1;
            e.dock_stage = 0;
            e.duty = .none;
            e.speed = 0;
            const warp = e.warp_ordered;
            self.clearGoal(e);
            // A route through the wormhole goes on from here.
            if (e.after_wormhole) |dest| {
                e.after_wormhole = null;
                e.warp_ordered = warp;
                self.setGoal(e, dest);
            }
        },
    }
}

/// Opening and closing: a mouth opens over its AnimationTime when a
/// ship waits at it and closes again after that long with no one
/// waiting. One kept up by a station collapses with its partner once the
/// station is gone (Wormhole::Simulate 0x4a6f20): fed06's eastern portal
/// goes so when the intro ends.
pub fn updateWormholes(self: *World) void {
    for (self.entities.items) |*w| {
        if (!w.alive or !isWormhole(w)) continue;
        const t = w.object_type.?;
        if (w.wormhole_station != 0 and w.wormhole_state != .collapsing) {
            const up = if (self.getConst(w.wormhole_station)) |s| s.alive else false;
            if (!up) {
                if (self.get(w.wormhole_partner)) |p| collapse(p);
                collapse(w);
            }
        }
        w.wormhole_idle += dt;
        switch (w.wormhole_state) {
            .closed => {},
            .opening => {
                w.wormhole_timer -= dt;
                if (w.wormhole_timer <= 0) w.wormhole_state = .open;
            },
            .open => if (w.wormhole_idle > t.wormhole_time) {
                w.wormhole_state = .closing;
                w.wormhole_timer = t.wormhole_time;
            },
            .closing => {
                w.wormhole_timer -= dt;
                if (w.wormhole_timer <= 0) w.wormhole_state = .closed;
            },
            .collapsing => {
                w.wormhole_timer -= dt;
                if (w.wormhole_timer <= 0) w.alive = false;
            },
        }
    }
}
