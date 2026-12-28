//! Orders and duties: move, warp, routes, construct, mine, alert levels and
//! autonomy, guard, patrol, scout, hunt, rally points. World's methods for
//! this live here; World (world.zig) names each, so they are called as
//! world.method() as before.

const std = @import("std");
const world = @import("world.zig");
const World = world.World;
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const economy = @import("economy.zig");
const ai = @import("ai.zig");
const Alert = world.Alert;
const Autonomy = world.Autonomy;
const Duty = world.Duty;
const Entity = world.Entity;
const Movement = world.Movement;
const Orbit = world.Orbit;
const PlanetSite = world.PlanetSite;
const SpecialAutonomy = world.SpecialAutonomy;
const craftRecord = world.craftRecord;
const dt = world.dt;
const guard_distance = world.guard_distance;
const isMothership = world.isMothership;
const min_warp_distance = world.min_warp_distance;
const orbit_gap = world.orbit_gap;
const planet_pick_box = world.planet_pick_box;
const planet_pick_margin = world.planet_pick_margin;
const ConstructError = World.ConstructError;
const costOf = World.costOf;
const destroy = World.destroy;
const distance = World.distance;
const nearest = World.nearest;
const updatePendingSpecials = World.updatePendingSpecials;

/// Move order at warp: as `order`, and the ship goes to warp on legs
/// longer than `min_warp_distance` (the game's Alt+right-click).
pub fn orderWarp(self: *World, id: u32, target: [3]f32) void {
    if (self.orderLocked(id)) return;
    if (self.get(id)) |e| {
        // Planned for warp from the start; a stale goal must not
        // keep the old path.
        if (e.goal) |g| if (distance(g, target) < 30) self.clearGoal(e);
        e.warp_ordered = true;
    }
    self.orderMove(id, target);
    if (self.get(id)) |e| {
        if (e.goal == null) e.warp_ordered = false;
    }
}

/// Move order; cancels an ordered attack and standing orders.
/// A move along `points` in order, as given (a mission script's path:
/// no pathfinding); the last point is the goal.
pub fn orderRoute(self: *World, id: u32, points: []const [3]f32) void {
    if (points.len > 0 and self.moveAfterWormhole(id, points[points.len - 1])) return;
    if (self.orderLocked(id)) return;
    if (points.len == 0) return;
    self.order(id, points[points.len - 1]);
    const e = self.get(id) orelse return;
    if (!e.alive or !e.movement.canMove()) return;
    self.followRoute(e, points);
}

/// Along a script path over and over (a path of type 2:
/// CraftProcess::Move_To_Formation goes back to its first point after
/// the last), fighting on the way like a patrol. After a fight the
/// ship picks up the route at its nearest point.
pub fn orderRouteLoop(self: *World, id: u32, points: []const [3]f32) void {
    if (self.orderLocked(id)) return;
    if (points.len < 2) return self.orderRoute(id, points);
    const e = self.get(id) orelse return;
    if (!e.alive or !e.movement.canMove()) return;
    self.startDuty(e, .route);
    var list: std.ArrayList([3]f32) = .empty;
    list.appendSlice(self.gpa, points) catch return;
    if (self.route_loops.fetchSwapRemove(id)) |kv| {
        var old = kv.value;
        old.deinit(self.gpa);
    }
    self.route_loops.put(self.gpa, id, list) catch {
        list.deinit(self.gpa);
        return;
    };
    self.followRoute(e, points);
    e.self_goal = true;
}

/// Resumes a looping route from its point nearest `e` (then on round).
pub fn resumeRouteLoop(self: *World, e: *Entity) void {
    const list = self.route_loops.getPtr(e.id) orelse {
        e.duty = .none;
        return;
    };
    const pts = list.items;
    var best: usize = 0;
    for (pts, 0..) |p, i| {
        if (distance(e.position, p) < distance(e.position, pts[best])) best = i;
    }
    // Start with the point after the nearest when that one is reached.
    if (distance(e.position, pts[best]) < 50) best = (best + 1) % pts.len;
    var round: std.ArrayList([3]f32) = .empty;
    defer round.deinit(self.gpa);
    round.appendSlice(self.gpa, pts[best..]) catch return;
    round.appendSlice(self.gpa, pts[0..best]) catch return;
    self.followRoute(e, round.items);
    e.self_goal = true;
}

/// Sets `e` moving through `points` as given (no pathfinding).
pub fn followRoute(self: *World, e: *Entity, points: []const [3]f32) void {
    self.clearGoal(e);
    e.goal = points[points.len - 1];
    e.target = points[0];
    if (points.len > 1) {
        var rest: std.ArrayList([3]f32) = .empty;
        rest.appendSlice(self.gpa, points[1..]) catch return;
        self.paths.put(self.gpa, e.id, rest) catch rest.deinit(self.gpa);
    }
}

pub fn order(self: *World, id: u32, target: [3]f32) void {
    if (self.orderLocked(id)) return;
    if (self.get(id)) |e| e.warp_ordered = false;
    self.orderMove(id, target);
}

pub fn orderMove(self: *World, id: u32, target: [3]f32) void {
    if (self.moveAfterWormhole(id, target)) return;
    if (self.get(id)) |e| if (e.alive and e.movement.canMove() and e.duty != .land) {
        self.leaveGroup(e);
        e.duty = .none;
        e.self_goal = false;
        e.impulse_only = false;
        e.post = null;
        e.after_wormhole = null;
        // Plan_A_Path searches a graph where linked wormhole mouths are
        // neighbours: go through one when that is cheaper.
        if (self.wormholeRoute(e, target)) |mouth| {
            const warp = e.warp_ordered;
            self.orderWormhole(id, mouth);
            e.after_wormhole = target;
            e.warp_ordered = warp;
            e.attack = null;
            return;
        }
        self.setGoal(e, target);
        e.attack = null;
        e.attack_ordered = false;
        e.mine_state = .off;
        e.trade_leg = .off;
        self.dropJob(e);
    };
}

/// Sends construction ship `id` to build `odf_name` at `site`, paying
/// now. The cost is refunded if the job is dropped before the station
/// is placed.
/// Where a planet base clicked at `point` and built by a ship at
/// `builder` would go, or null when no planet is there. `ok` as PlanetMiningBaseClass::CanPlaceHere
/// (0x4a9cf0): the planet has metal and no base (ResourceInterface::
/// GetOrbitalStation); also none on its way (CanStillPlaceHere).
pub fn planetBaseSite(self: *const World, point: [3]f32, builder: [3]f32) ?PlanetSite {
    var best: ?*const Entity = null;
    var best_d: f32 = std.math.inf(f32);
    for (self.entities.items) |*p| {
        if (!p.alive) continue;
        const pt = p.object_type orelse continue;
        if (pt.kind != .planet) continue;
        const dx = p.position[0] - point[0];
        const dz = p.position[2] - point[2];
        if (@abs(dx) > planet_pick_box or @abs(dz) > planet_pick_box) {
            // The box search finds objects by position; a large
            // planet still counts when the click is on it.
            if (@sqrt(dx * dx + dz * dz) > pt.radius + planet_pick_margin) continue;
        }
        const d = @sqrt(dx * dx + dz * dz);
        if (d > pt.radius + planet_pick_margin or d >= best_d) continue;
        best = p;
        best_d = d;
    }
    const p = best orelse return null;
    const pt = p.object_type.?;
    const angle = std.math.atan2(builder[0] - p.position[0], builder[2] - p.position[2]);
    const r = pt.radius + orbit_gap;
    var ok = if (pt.resource) |res| res.amounts[@backingInt(types.Cargo.metal)] > 0 else false;
    for (self.entities.items) |*o| {
        if (!o.alive) continue;
        if (o.orbit) |ob| if (ob.planet == p.id) {
            ok = false;
        };
        if (o.job) |j| if (j.orbit) |ob| if (ob.planet == p.id) {
            ok = false;
        };
    }
    return .{
        .planet = p.id,
        .angle = angle,
        .site = .{ p.position[0] + r * @sin(angle), p.position[1], p.position[2] + r * @cos(angle) },
        .ok = ok,
    };
}

/// Planet bases circle their planet once every `orbitTime` seconds
/// once built (PlanetMiningBase::Simulate 0x4b7090: angle += 2 pi /
/// orbitTime x dt, facing along the angle).
pub fn updateOrbits(self: *World) void {
    for (self.entities.items) |*e| {
        if (!e.alive or !e.complete()) continue;
        if (e.orbit == null) continue;
        const ob = &e.orbit.?;
        const t = e.object_type orelse continue;
        const p = self.get(ob.planet) orelse continue;
        if (!p.alive) continue;
        const pt = p.object_type orelse continue;
        ob.angle += std.math.tau / @max(t.orbit_time, 0.1) * dt;
        if (ob.angle > std.math.pi) ob.angle -= std.math.tau;
        const r = pt.radius + orbit_gap;
        e.position = .{ p.position[0] + r * @sin(ob.angle), p.position[1], p.position[2] + r * @cos(ob.angle) };
        e.heading = ob.angle;
    }
}

/// The mission script's AddToAdLog (0x458280, DebriefingData::
/// CreateShip for a live craft): counted in the Admiral's Log again.
pub fn addToLog(self: *World, id: u32) void {
    const e = self.get(id) orelse return;
    if (!e.alive or self.log.isRecorded(id)) return;
    if (craftRecord(e, self.tick)) |r| self.log.created(self.gpa, r);
}

/// RemoveFromAdLog (0x458260): out of the Admiral's Log.
pub fn removeFromLog(self: *World, id: u32) void {
    self.log.remove(id);
}

pub fn orderConstruct(self: *World, table: *types.Table, id: u32, odf_name: []const u8, site: [3]f32) (ConstructError || Allocator.Error)!void {
    const e = self.get(id) orelse return error.NotAConstructor;
    const bt = e.object_type orelse return error.NotAConstructor;
    if (!e.alive or bt.build_items.len == 0 or !e.movement.canMove()) return error.NotAConstructor;
    if (e.job != null) return error.Busy;
    // An embryo grows into one thing.
    if (bt.evolver and e.queueLen() > 0) return error.Busy;
    for (bt.build_items) |item| {
        if (std.ascii.eqlIgnoreCase(item, odf_name)) break;
    } else return error.NotBuildable;
    const t = try table.get(odf_name);
    if (t.missing) return error.NotBuildable;
    if (!self.techPossible(e.team, odf_name)) return error.NotBuildable;
    if (!self.techAllows(e.team, odf_name)) return error.Locked;
    const team = self.teamResources(e.team) orelse return error.CannotAfford;
    const cost = costOf(t);
    // A planet base goes on the planet clicked.
    var spot = site;
    var circle: ?Orbit = null;
    if (t.planet_base) {
        const ps = self.planetBaseSite(site, e.position) orelse return error.NotBuildable;
        if (!ps.ok) return error.NotBuildable;
        spot = ps.site;
        circle = .{ .planet = ps.planet, .angle = ps.angle };
    }
    // Paid on arrival (ConstructionRig::StartBuild).
    _ = team;
    _ = cost;
    e.job = .{ .object_type = t, .site = spot, .orbit = circle };
    e.attack = null;
    e.attack_ordered = false;
    self.clearGoal(e);
}

/// Ends a construction ship's job; refunds it if nothing was placed.
/// A placed station stays, unfinished.
pub fn dropJob(self: *World, e: *Entity) void {
    const job = e.job orelse return;
    if (job.station == null and job.paid) {
        if (self.teamResources(e.team)) |team| team.add(self.teamCost(e.team, job.object_type));
    }
    e.job = null;
}

/// Sends a freighter to mine `moon_id` (null: the nearest moon).
pub fn orderMine(self: *World, id: u32, moon_id: ?u32) void {
    if (self.orderLocked(id)) return;
    const e = self.get(id) orelse return;
    if (!e.alive or e.object_type == null or e.object_type.?.miner == null) return;
    e.moon = moon_id;
    e.mine_state = if (e.cargo > 0 and moon_id == null) .to_dock else .to_moon;
    e.attack = null;
    e.attack_ordered = false;
}

/// The 8472 mothership while Species' Mothership Movement is off.
/// Orders the ship refuses: a mothership that may not move, or a ship
/// on priority repair (until it is whole).
pub fn orderLocked(self: *const World, id: u32) bool {
    const e = self.getConst(id) orelse return false;
    if (e.priority_repair) return true;
    // Inside a wormhole, waiting to come out (Wormhole::StuffCraft).
    if (e.duty == .wormhole and e.dock_stage == World.stuffed_stage) return true;
    if (self.mothers_move) return false;
    return isMothership(e);
}

pub fn setAlert(self: *World, id: u32, a: Alert) void {
    if (self.get(id)) |e| {
        e.alert = a;
        if (a == .green and !e.attack_ordered) e.attack = null;
    }
}

pub fn setMoveAutonomy(self: *World, id: u32, a: Autonomy) void {
    if (self.get(id)) |e| e.move_autonomy = a;
}

pub fn setSpecialAutonomy(self: *World, id: u32, a: SpecialAutonomy) void {
    if (!self.auto_special) return;
    if (self.get(id)) |e| e.special_autonomy = a;
}

/// Whether a computer player runs the team.
pub fn isComputer(self: *const World, team: i32) bool {
    return team >= 0 and team < economy.max_teams and self.ai[@intCast(team)] != null;
}

/// Gives a team a computer player. Its craft use their special weapons
/// freely (CraftProcess::Init 0x42f7ee), later ones from `spawn`.
pub fn setComputer(self: *World, team: usize, state: ai.State) void {
    if (self.ai[team] == null and self.auto_special) for (self.entities.items) |*e| {
        if (e.team == @as(i32, @intCast(team))) e.special_autonomy = .high;
    };
    self.ai[team] = state;
}

/// Clears what a ship is doing and gives it standing order `d`.
pub fn startDuty(self: *World, e: *Entity, d: Duty) void {
    // A landing colony ship takes no more orders.
    if (e.duty == .land) return;
    self.leaveGroup(e);
    self.clearGoal(e);
    e.attack = null;
    e.attack_ordered = false;
    e.mine_state = .off;
    self.dropJob(e);
    e.duty = d;
    e.duty_timer = 0;
    e.self_goal = false;
    // Out of any queue it was in.
    e.dock_stage = 0;
    e.stretch = 1;
}

/// Guard: stay near `target_id` and fight what comes near it.
pub fn orderGuard(self: *World, id: u32, target_id: u32) void {
    if (self.orderLocked(id)) return;
    const e = self.get(id) orelse return;
    const g = self.get(target_id) orelse return;
    if (!e.alive or !g.alive or id == target_id or !e.movement.canMove()) return;
    self.startDuty(e, .guard);
    e.duty_target = target_id;
}

/// Patrol between where the ship is and `point`, fighting on the way.
pub fn orderPatrol(self: *World, id: u32, point: [3]f32) void {
    if (self.orderLocked(id)) return;
    const e = self.get(id) orelse return;
    if (!e.alive or !e.movement.canMove()) return;
    self.startDuty(e, .patrol);
    e.duty_points = .{ e.position, .{ point[0], e.position[1], point[2] } };
    e.duty_leg = 1;
    self.setGoal(e, e.duty_points[1]);
    e.self_goal = true;
}

/// Scout: fly to random places on the map.
pub fn orderScout(self: *World, id: u32) void {
    if (self.orderLocked(id)) return;
    const e = self.get(id) orelse return;
    if (!e.alive or !e.movement.canMove()) return;
    self.startDuty(e, .scout);
}

/// Search and destroy: roam the map and attack whatever is found.
pub fn orderHunt(self: *World, id: u32) void {
    if (self.orderLocked(id)) return;
    const e = self.get(id) orelse return;
    if (!e.alive or !e.movement.canMove() or e.weapons().len == 0) return;
    self.startDuty(e, .hunt);
}

/// Rally point: where `id`'s newly built ships go.
pub fn setRally(self: *World, id: u32, point: [3]f32) void {
    if (self.get(id)) |e| e.rally = point;
}

pub fn updateDuty(self: *World, e: *Entity) void {
    switch (e.duty) {
        .none => {},
        .guard => {
            const g = self.get(e.duty_target) orelse {
                e.duty = .none;
                return;
            };
            if (!g.alive) {
                e.duty = .none;
                return;
            }
            if (e.attack != null) return;
            if (distance(e.position, g.position) > guard_distance) {
                if (e.goal == null or distance(e.goal.?, g.position) > 100) {
                    self.setGoal(e, g.position);
                    e.self_goal = true;
                }
            } else if (e.goal != null and e.self_goal) {
                self.clearGoal(e);
                e.speed = 0;
            }
        },
        .patrol => if (e.attack == null and e.goal == null) {
            e.duty_leg ^= 1;
            self.setGoal(e, e.duty_points[e.duty_leg]);
            e.self_goal = true;
        },
        .route => if (e.attack == null and e.goal == null) self.resumeRouteLoop(e),
        .scout, .hunt => if (e.attack == null and e.goal == null) {
            self.setGoal(e, self.randomMapPoint(e.position[1]));
            e.self_goal = true;
        },
        .decommission => self.updateDecommission(e),
        .colonize => self.updateColonize(e),
        .land => self.updateLanding(e),
        .transport => self.updateTransport(e),
        .repair => self.updateRepair(e),
        .mend => self.updateMend(e),
        .wormhole => self.updateWormholeTrip(e),
        // updatePendingSpecials drives it.
        .special => {},
    }
}
