//! Moving: paths and goals, station placement, warp, keeping ships apart,
//! staying on the map. World's methods for this live here; World
//! (world.zig) names each, so they are called as world.method() as before.

const std = @import("std");
const world = @import("world.zig");
const World = world.World;
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const economy = @import("economy.zig");
const nav = @import("nav.zig");
const placement = @import("placement.zig");
const Entity = world.Entity;
const drop_warp_distance = world.drop_warp_distance;
const dt = world.dt;
const min_warp_distance = world.min_warp_distance;
const warp_engine_fraction = world.warp_engine_fraction;
const distance = World.distance;
const hash = World.hash;
const order = World.order;
const orderWarp = World.orderWarp;

/// Builds the obstacle grid from the current entities' types.
/// A hash of the standing stations, to notice placements and losses.
pub fn stationSignature(self: *const World) u64 {
    var h = std.hash.Wyhash.init(0x57a7);
    for (self.entities.items) |*e| {
        if (!e.alive) continue;
        const t = e.object_type orelse continue;
        if (t.movement.canMove()) continue;
        switch (t.kind) {
            .starbase, .shipyard, .mining, .research, .sensor, .trading_station, .station => {},
            else => continue,
        }
        h.update(std.mem.asBytes(&e.id));
        h.update(std.mem.asBytes(&e.position));
    }
    return h.final();
}

pub fn buildNav(self: *World) !void {
    self.nav_station_sig = self.stationSignature();
    var obstacles: std.ArrayList(nav.Obstacle) = .empty;
    defer obstacles.deinit(self.gpa);
    var stamps: std.ArrayList(nav.Stamp) = .empty;
    defer stamps.deinit(self.gpa);
    var points: std.ArrayList([3]f32) = .empty;
    defer points.deinit(self.gpa);
    self.nebulae.clearRetainingCapacity();
    for (self.entities.items) |e| {
        try points.append(self.gpa, e.position);
        const t = e.object_type orelse continue;
        if (t.nebula != null and t.effect_radius > 0) try self.nebulae.append(self.gpa, e.id);
        if (nav.obstacleFor(t, e.position, self.path_cfg.dewarp, self.path_cfg.deep_space)) |o| try obstacles.append(self.gpa, o);
        var buf: [2]nav.Stamp = undefined;
        try stamps.appendSlice(self.gpa, nav.stampsFor(t, e.position, self.path_cfg, &buf));
    }
    if (self.nav_grid) |*g| g.deinit();
    self.nav_grid = null;
    self.nav_grid = try nav.Grid.init(self.gpa, obstacles.items, stamps.items, points.items, self.bounds, self.path_cfg);
}

/// Sends `e` to `goal` along a path around obstacles. A goal close to
/// the current one keeps the path (only its end moves).
pub fn setGoal(self: *World, e: *Entity, goal: [3]f32) void {
    if (e.goal) |g| if (distance(g, goal) < 30) {
        e.goal = goal;
        if (self.paths.getPtr(e.id)) |p| {
            if (p.items.len > 0) p.items[p.items.len - 1] = goal else e.target = goal;
        } else e.target = goal;
        return;
    };
    // A warp order outlives the re-plan (orderWarp sets it first).
    const warp_ordered = e.warp_ordered;
    self.clearGoal(e);
    e.warp_ordered = warp_ordered;
    e.goal = goal;
    const grid_opt: ?*nav.Grid = if (self.nav_grid) |*g| (if (self.path_planning) g else null) else null;
    const grid = grid_opt orelse {
        e.target = goal;
        return;
    };
    const move: nav.Move = .{
        .impulse = self.impulseOf(e),
        .warp = if (self.mayWarp(e) and e.movement.warp_speed > self.impulseOf(e)) e.movement.warp_speed else 0,
    };
    const waypoints = grid.path(self.gpa, e.position, goal, move) catch {
        e.target = goal;
        return;
    };
    defer self.gpa.free(waypoints);
    if (waypoints.len == 0) {
        // Unreachable: stay.
        e.goal = null;
        return;
    }
    e.target = waypoints[0];
    if (waypoints.len > 1) {
        var rest: std.ArrayList([3]f32) = .empty;
        rest.appendSlice(self.gpa, waypoints[1..]) catch return;
        self.paths.put(self.gpa, e.id, rest) catch rest.deinit(self.gpa);
    }
}

pub fn clearGoal(self: *World, e: *Entity) void {
    e.goal = null;
    e.target = null;
    e.warping = false;
    e.warp_ordered = false;
    if (self.paths.fetchSwapRemove(e.id)) |kv| {
        var list = kv.value;
        list.deinit(self.gpa);
    }
}

/// Next waypoint once the current one is reached; warp on long legs
/// outside no-warp zones.
pub fn followPath(self: *World, e: *Entity) void {
    if (e.goal == null) return;
    if (e.target == null) {
        if (self.paths.getPtr(e.id)) |p| if (p.items.len > 0) {
            e.target = p.orderedRemove(0);
        };
        if (e.target == null) {
            self.clearGoal(e);
            return;
        }
    }
    var remaining = distance(e.position, e.target.?);
    if (self.paths.getPtr(e.id)) |p| {
        var a = e.target.?;
        for (p.items) |b| {
            remaining += distance(a, b);
            a = b;
        }
    }
    const no_warp = self.warpSuppressed(e);
    if (!self.mayWarp(e) or e.movement.warp_speed <= e.movement.max_speed or no_warp or remaining < drop_warp_distance) {
        e.warping = false;
    } else if (remaining > min_warp_distance) {
        e.warping = true;
    }
}

/// The station placement grid with every object's block in it (null
/// without map bounds); the caller deinits it.
pub fn placementGrid(self: *const World, gpa: Allocator) !?placement.Grid {
    const b = self.bounds orelse return null;
    var g = try placement.Grid.init(gpa, self.placement_cfg, b);
    for (self.entities.items) |*e| {
        if (!e.alive) continue;
        const t = e.object_type orelse continue;
        if (placement.blockFor(t, e.position)) |r| g.block(r);
    }
    return g;
}

/// Whether a station of type `t` may be built at `p` on `grid`
/// (GameObjectClass::CanPlaceHere: Station_Placement::
/// Is_Clear_For_Placement with its footprint and `footprintBuffer`).
/// Whether a station of type `t` may go at `p`: a clear footprint on
/// the placement grid, and no object standing in it
/// (Station_Placement::Is_Clear_For_Placement 0x494de0): an object
/// whose centre lies within the footprint grown by `footprintBuffer`
/// blocks it, except `ignore` (the construction ship), stations (the
/// grid has them), nebulae and latinum nebulae. We test ships; the
/// other objects block through the grid.
pub fn canPlace(self: *const World, grid: *const placement.Grid, t: *const types.ObjectType, p: [3]f32, ignore: u32) bool {
    const b = self.bounds orelse return true;
    const fp = placement.footprint(t, p);
    if (!grid.clear(fp, t.footprint_buffer, b)) return false;
    const r = fp.grow(t.footprint_buffer);
    for (self.entities.items) |*o| {
        if (!o.alive or o.id == ignore) continue;
        // Stations, planets, moons and fields are on the grid
        // already; nebulae never block: ships are what is left.
        const ot = o.object_type orelse continue;
        if (!ot.movement.canMove()) continue;
        const x = o.position[0];
        const z = o.position[2];
        if (x > r.x0 and x < r.x1 and z > r.z0 and z < r.z1) return false;
    }
    return true;
}

/// Whether `e` cannot be at warp now (cHoverCraftControlBase::
/// mPreWarpCheck 0x4b3b30): its engines below 60%, a nebula limiting
/// its speed to its impulse speed or less (Metreon, Mutara, Fluidic),
/// or within a planet's or black hole's warp-suppression radius plus
/// its own. A ship at warp drops out when this turns true.
pub fn warpSuppressed(self: *const World, e: *const Entity) bool {
    if (e.object_type) |t| {
        const engines = t.subsystems[@backingInt(types.Subsystem.engines)];
        if (engines > 0 and e.systems[@backingInt(types.Subsystem.engines)] < engines * warp_engine_fraction) return true;
    }
    if (e.nebula_speed_limit >= 0 and e.nebula_speed_limit <= self.impulseOf(e)) return true;
    const g = if (self.nav_grid) |*g| g else return false;
    const own = if (e.object_type) |t| t.radius else 0;
    return g.noWarp(e.position[0], e.position[2], own);
}

/// Ships warp when ordered to; computer players' ships on their own.
pub fn mayWarp(self: *const World, e: *const Entity) bool {
    if (!self.allow_warp) return false;
    if (e.warp_ordered) return true;
    if (e.impulse_only) return false;
    return e.team >= 0 and e.team < economy.max_teams and self.ai[@intCast(e.team)] != null;
}

pub fn impulseOf(self: *const World, e: *const Entity) f32 {
    // CraftClass::GetImpulseSpeed: x the team's engine upgrade.
    return (if (e.impulse_speed > 0) e.impulse_speed else e.movement.max_speed) * self.teamUpgrades(e.team).speed;
}

/// Ships push apart when overlapping and out of solid obstacles.
pub fn separate(self: *World) void {
    const items = self.entities.items;
    for (items, 0..) |*a, i| {
        if (!separable(a)) continue;
        const ra = shipRadius(a);
        for (items[i + 1 ..]) |*b| {
            if (!self.collision_prevention) break;
            if (!separable(b)) continue;
            const rb = shipRadius(b);
            const dx = b.position[0] - a.position[0];
            const dz = b.position[2] - a.position[2];
            const d2 = dx * dx + dz * dz;
            const min = ra + rb;
            if (d2 >= min * min) continue;
            const d = @sqrt(d2);
            // Coincident ships separate along x, by id order.
            const nx = if (d > 1e-3) dx / d else 1;
            const nz = if (d > 1e-3) dz / d else 0;
            const push = @min((min - d) * 0.5, 20 * dt * 10);
            a.position[0] -= nx * push * 0.5;
            a.position[2] -= nz * push * 0.5;
            b.position[0] += nx * push * 0.5;
            b.position[2] += nz * push * 0.5;
            // Crowded at the destination: close enough counts as there.
            self.arriveIfCrowded(a);
            self.arriveIfCrowded(b);
        }
        if (self.nav_grid) |*g| g.pushOut(&a.position, ra);
        for (items) |*st| {
            if (!st.alive or st.movement.canMove()) continue;
            const t = st.object_type orelse continue;
            if (!types.isStation(t.kind) or t.radius <= 0) continue;
            // Freighters dock at their own station (in its line);
            // builders stay by theirs.
            if (a.dock == st.id and (a.mine_state == .to_dock or a.mine_state == .unloading)) continue;
            if (a.job) |j| if (j.station == st.id) continue;
            const r = t.radius * 0.8 + ra;
            const dx = a.position[0] - st.position[0];
            const dz = a.position[2] - st.position[2];
            const d2 = dx * dx + dz * dz;
            if (d2 >= r * r) continue;
            const d = @sqrt(d2);
            const nx = if (d > 1e-3) dx / d else 1;
            const nz = if (d > 1e-3) dz / d else 0;
            a.position[0] = st.position[0] + nx * r;
            a.position[2] = st.position[2] + nz * r;
            self.arriveIfCrowded(a);
        }
    }
}

pub fn arriveIfCrowded(self: *World, e: *Entity) void {
    const g = e.goal orelse return;
    if (self.paths.get(e.id)) |p| if (p.items.len > 0) return;
    if (distance(e.position, g) <= shipRadius(e) * 4) {
        self.clearGoal(e);
        e.speed = 0;
    }
}

pub fn separable(e: *const Entity) bool {
    if (!e.alive or !e.movement.canMove() or e.exit_from != 0) return false;
    // In a repair or unloading line (OrientedQueueManager moves it).
    return e.dock_stage == 0;
}

pub fn shipRadius(e: *const Entity) f32 {
    const r = if (e.object_type) |t| t.radius else 0;
    return if (r > 0) r * 0.8 else 20;
}

/// Turns a stopped ship toward `point` at its turn rate; true once it
/// faces it (within the 0.98 cosine ColonyShipProcess uses).
pub fn turnToward(self: *World, e: *Entity, point: [3]f32) bool {
    _ = self;
    const dx = point[0] - e.position[0];
    const dz = point[2] - e.position[2];
    if (dx * dx + dz * dz < 1e-6) return true;
    const want = std.math.atan2(dx, dz);
    var diff = want - e.heading;
    while (diff > std.math.pi) diff -= 2 * std.math.pi;
    while (diff < -std.math.pi) diff += 2 * std.math.pi;
    const turn = e.movement.turn_rate * dt;
    if (@abs(diff) <= turn) e.heading = want else e.heading += std.math.sign(diff) * turn;
    return @cos(want - e.heading) > 0.98;
}

/// A random point inside the area the map's objects span.
pub fn randomMapPoint(self: *World, y: f32) [3]f32 {
    var lo: [2]f32 = .{ std.math.floatMax(f32), std.math.floatMax(f32) };
    var hi: [2]f32 = .{ -std.math.floatMax(f32), -std.math.floatMax(f32) };
    for (self.entities.items) |*o| if (o.alive) {
        lo = .{ @min(lo[0], o.position[0]), @min(lo[1], o.position[2]) };
        hi = .{ @max(hi[0], o.position[0]), @max(hi[1], o.position[2]) };
    };
    if (lo[0] > hi[0]) return .{ 0, y, 0 };
    const r = self.rng.random();
    return .{ lo[0] + r.float(f32) * (hi[0] - lo[0]), y, lo[1] + r.float(f32) * (hi[1] - lo[1]) };
}

/// GameObject::UpdatePosition with the force-onto-map flag: back inside
/// the bounds, 100 units in from the edges (0.1 more at the far ones).
pub fn keepOnMap(self: *World, e: *Entity) void {
    const b = self.bounds orelse return;
    if (!e.force_onto_map) return;
    const margin = 100;
    inline for (.{ 0, 2 }) |k| {
        if (e.position[k] > b[1][k] - margin) e.position[k] = b[1][k] - margin - 0.1;
        if (e.position[k] < b[0][k] + margin) e.position[k] = b[0][k] + margin;
    }
    e.position[1] = std.math.clamp(e.position[1], b[0][1], @max(b[0][1], b[1][1]));
}
