//! Navigation on the ground plane: the solid obstacles ships are pushed
//! out of, warp-suppression zones, and the path planner.
//!
//! The planner follows the original Path_Planner (docs/re/warp.md): two
//! cost maps over the whole map, one for impulse moves and one for moves at
//! warp, into which planets, black holes, nebulae and asteroid fields stamp
//! square (or round) footprints with a cost per cell. A* finds the cheapest
//! route; it is then straightened where a straight line costs no more.
//! Height is ignored, like everywhere in the simulation.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const placement = @import("placement.zig");

pub const Obstacle = struct {
    x: f32,
    z: f32,
    /// Solid radius (0 = not solid).
    radius: f32,
    /// No-warp radius (0 = none).
    dewarp: f32,
    /// Deep space: a sphere around height `y` that ships pass above and
    /// below; it neither blocks paths nor pushes ships at other heights.
    sphere: bool = false,
    y: f32 = 0,
};

/// What a path is planned for: whether the mover goes at warp (then the
/// warp cost map is used, like the original's g_warpPathPlanner).
pub const Move = struct {
    impulse: f32 = 100,
    warp: f32 = 0,

    fn atWarp(self: Move) bool {
        return self.warp > self.impulse;
    }
};

/// RTS_CFG's cfgPLANET_DEWARP_RADIUS_MULTIPLIER and
/// cfgBLACKHOLE_DEWARP_RADIUS_MULTIPLIER (stock values by default):
/// PlanetClass and BlackHoleClass GetWarpSuppressionRadius (0x4a9920,
/// 0x49d470) multiply the class's model radius by them.
pub const Dewarp = struct {
    planet: f32 = 5,
    black_hole: f32 = 125,

    /// The warp-suppression radius of type `t` (0: none). Black holes
    /// without model size data use their `GravityRadius`.
    pub fn radius(self: Dewarp, t: *const types.ObjectType) f32 {
        return switch (t.kind) {
            .planet => t.radius * self.planet,
            .black_hole => if (t.radius > 0) t.radius * self.black_hole else t.gravity_radius,
            else => 0,
        };
    }
};

/// A cell cost that cannot be crossed (IMPASSABLE_TERRAIN).
pub const impassable: i32 = -1;

/// RTS_CFG.h's path planning values (stock values by default; mapview
/// reads them at run time).
pub const PathConfig = struct {
    /// DEFAULT_TERRAIN_VALUE: open space.
    default_cost: i32 = 100,
    /// OFF_MAP_PATHING_COST.
    off_map_cost: i32 = 90000,
    /// cfg_WARP_INHIBITION_COST and cfg_WARP_INHIBITION_BUFFER: planets'
    /// no-warp zones (and nebulae) in the warp map.
    warp_inhibition_cost: i32 = 400,
    warp_inhibition_buffer: f32 = 80,
    /// NEBULAE_PATHING_SAFETY_COEFFICIENT: nebula footprint per `effectRadius`.
    nebula_safety: f32 = 1.8,
    /// ASTEROID_BELT_PATHING_COST, and FORMATION_SPACING: the costly ring
    /// around a field's impassable core.
    asteroid_cost: i32 = 400,
    formation_spacing: f32 = 100,
    /// cfg_ALMOST_INTRAVERSIBLE: stations' footprints in both maps
    /// (CraftClass::AddToPathPlanners 0x4c0e40).
    almost_intraversible: i32 = 300,
    /// WORMHOLE_PATHING_COST: what going through a linked wormhole pair
    /// adds to a route (Path_Planner::Link_Wormhole_Pair_To_Graph
    /// 0x40f600 makes the pair neighbours in the A* graph).
    wormhole_cost: f32 = 500,
    /// BLACKHOLE_PATHING_COST and BLACKHOLE_PATHING_SAFETY_COEFFICIENT
    /// (footprint per `EventRadius`).
    black_hole_cost: i32 = impassable,
    black_hole_safety: f32 = 1.5,
    dewarp: Dewarp = .{},
    /// Deep space map depth (GameSetup::GetMapDepth 2): planets cost
    /// cfg_WARP_INHIBITION_COST in both maps instead of being impassable
    /// (Planet::InitializeGeometry 0x4b4f0d).
    deep_space: bool = false,
};

/// A footprint stamped into the cost maps: a square of half-side `half`
/// (or a circle of that radius) with a cost for each map (null: untouched).
pub const Stamp = struct {
    x: f32,
    z: f32,
    half: f32,
    /// A rectangle: half its depth (z); `half` is then half its width.
    half_z: ?f32 = null,
    circle: bool = false,
    normal: ?i32 = null,
    warp: ?i32 = null,
};

/// Planets are stamped as squares of their radius times this
/// (Planet::InitializeGeometry 0x4b4e20).
const planet_footprint: f32 = 1.1;

pub const cell: f32 = 100;
/// Ships are kept this far inside the map's bounds (World.keepOnMap).
pub const map_margin: f32 = 100;

/// The solid obstacle an object of type `t` at `p` forms, if any.
pub fn obstacleFor(t: *const types.ObjectType, p: [3]f32, dewarp: Dewarp, deep_space: bool) ?Obstacle {
    var o: Obstacle = .{ .x = p[0], .z = p[2], .radius = 0, .dewarp = dewarp.radius(t) };
    switch (t.kind) {
        .planet => {
            o.radius = t.radius;
            if (deep_space) {
                o.sphere = true;
                o.y = p[1];
            }
        },
        .asteroid => o.radius = if (t.field_radius > 0) t.field_radius else t.radius,
        .black_hole => o.radius = t.event_radius,
        else => return null,
    }
    if (o.radius <= 0 and o.dewarp <= 0) return null;
    return o;
}

/// The footprints an object of type `t` at `p` stamps, in the original's
/// order (later ones overwrite earlier ones).
pub fn stampsFor(t: *const types.ObjectType, p: [3]f32, cfg: PathConfig, out: *[2]Stamp) []Stamp {
    const x = p[0];
    const z = p[2];
    switch (t.kind) {
        .planet => {
            if (t.radius <= 0) return out[0..0];
            const cost: i32 = if (cfg.deep_space) cfg.warp_inhibition_cost else impassable;
            out[0] = .{ .x = x, .z = z, .half = t.radius * planet_footprint, .normal = cost, .warp = cost };
            const r = cfg.dewarp.radius(t);
            if (r <= 0) return out[0..1];
            out[1] = .{ .x = x, .z = z, .half = r + cfg.warp_inhibition_buffer, .circle = true, .warp = cfg.warp_inhibition_cost };
            return out[0..2];
        },
        .black_hole => {
            if (t.event_radius <= 0) return out[0..0];
            out[0] = .{ .x = x, .z = z, .half = t.event_radius * cfg.black_hole_safety, .normal = cfg.black_hole_cost, .warp = cfg.black_hole_cost };
            return out[0..1];
        },
        .nebula => {
            const n = t.nebula orelse return out[0..0];
            if (!n.add_to_path_planner or t.effect_radius <= 0) return out[0..0];
            out[0] = .{ .x = x, .z = z, .half = t.effect_radius * cfg.nebula_safety, .normal = @intFromFloat(n.pathing_cost), .warp = cfg.warp_inhibition_cost };
            return out[0..1];
        },
        .asteroid => {
            if (t.field_radius > 0) {
                out[0] = .{ .x = x, .z = z, .half = t.field_radius + cfg.formation_spacing, .normal = cfg.asteroid_cost, .warp = cfg.asteroid_cost };
                out[1] = .{ .x = x, .z = z, .half = t.field_radius, .normal = impassable, .warp = impassable };
                return out[0..2];
            }
            if (t.radius <= 0) return out[0..0];
            out[0] = .{ .x = x, .z = z, .half = t.radius, .normal = impassable, .warp = impassable };
            return out[0..1];
        },
        .starbase, .shipyard, .mining, .research, .sensor, .trading_station, .station => {
            // CraftClass::AddToPathPlanners: the footprint (model box plus
            // the side buffers) costs cfg_ALMOST_INTRAVERSIBLE in both
            // maps. Mobile stations (8472's) stamp nothing.
            if (t.movement.canMove()) return out[0..0];
            const r = placement.footprint(t, p);
            if (r.x1 <= r.x0 or r.z1 <= r.z0) return out[0..0];
            out[0] = .{ .x = (r.x0 + r.x1) / 2, .z = (r.z0 + r.z1) / 2, .half = (r.x1 - r.x0) / 2, .half_z = (r.z1 - r.z0) / 2, .normal = cfg.almost_intraversible, .warp = cfg.almost_intraversible };
            return out[0..1];
        },
        else => return out[0..0],
    }
}

pub const Grid = struct {
    gpa: Allocator,
    obstacles: []const Obstacle,
    origin_x: f32,
    origin_z: f32,
    w: u32,
    h: u32,
    /// Cost per cell for impulse moves and for moves at warp
    /// (`impassable`, or the cost per 100 units of travel).
    cost: []i32,
    warp_cost: []i32,
    /// Cells outside the map (less `map_margin`): footprints reaching
    /// over the edge do not make them cheaper (ships cannot go there).
    off_map: []bool,
    /// The cheapest passable cost in each map (for the A* estimate).
    min_cost: [2]i32,

    /// Covers the map's `bounds` with a 500-unit margin (as the original's
    /// quadtree), or else all obstacles, stamps and `extra` points with a
    /// 2000-unit margin. Cells outside the bounds (less `map_margin`) cost
    /// `off_map_cost`.
    pub fn init(gpa: Allocator, obstacles: []const Obstacle, stamps: []const Stamp, extra: []const [3]f32, bounds: ?[2][3]f32, cfg: PathConfig) !Grid {
        var min_x: f32 = 0;
        var min_z: f32 = 0;
        var max_x: f32 = 1000;
        var max_z: f32 = 1000;
        if (bounds) |b| {
            min_x = b[0][0] - 500;
            min_z = b[0][2] - 500;
            max_x = b[1][0] + 500;
            max_z = b[1][2] + 500;
        } else {
            var first = true;
            for (obstacles) |o| grow(&first, &min_x, &min_z, &max_x, &max_z, o.x, o.z);
            for (stamps) |st| grow(&first, &min_x, &min_z, &max_x, &max_z, st.x, st.z);
            for (extra) |p| grow(&first, &min_x, &min_z, &max_x, &max_z, p[0], p[2]);
            min_x -= 2000;
            min_z -= 2000;
            max_x += 2000;
            max_z += 2000;
        }
        const w: u32 = @intFromFloat(@ceil((max_x - min_x) / cell));
        const h: u32 = @intFromFloat(@ceil((max_z - min_z) / cell));
        const n = @as(usize, w) * h;
        const cost = try gpa.alloc(i32, n);
        errdefer gpa.free(cost);
        const warp_cost = try gpa.alloc(i32, n);
        errdefer gpa.free(warp_cost);
        const off_map = try gpa.alloc(bool, n);
        errdefer gpa.free(off_map);
        var g: Grid = .{
            .gpa = gpa,
            .obstacles = try gpa.dupe(Obstacle, obstacles),
            .origin_x = min_x,
            .origin_z = min_z,
            .w = w,
            .h = h,
            .cost = cost,
            .warp_cost = warp_cost,
            .off_map = off_map,
            .min_cost = .{ cfg.default_cost, cfg.default_cost },
        };
        for (0..n) |i| {
            const c = g.center(@intCast(i % w), @intCast(i / w));
            const off = if (bounds) |b| c[0] < b[0][0] + map_margin or c[0] > b[1][0] - map_margin or c[1] < b[0][2] + map_margin or c[1] > b[1][2] - map_margin else false;
            g.off_map[i] = off;
            g.cost[i] = if (off) cfg.off_map_cost else cfg.default_cost;
            g.warp_cost[i] = g.cost[i];
        }
        for (stamps) |st| g.stamp(st);
        for ([2][]const i32{ g.cost, g.warp_cost }, 0..) |costs, k| {
            for (costs) |c| if (c != impassable and c > 0) {
                g.min_cost[k] = @min(g.min_cost[k], c);
            };
            g.min_cost[k] = @max(g.min_cost[k], 1);
        }
        return g;
    }

    /// Writes a footprint: cells whose centre lies inside take its cost
    /// (Path_Planner::Add_Rectangle 0x40c7e0 / Add_Circle 0x40cb00; the
    /// last write wins, except that impassable cells stay impassable).
    fn stamp(self: *Grid, st: Stamp) void {
        const hz = st.half_z orelse st.half;
        const x0 = self.cellX(st.x - st.half);
        const x1 = self.cellX(st.x + st.half);
        const z0 = self.cellZ(st.z - hz);
        const z1 = self.cellZ(st.z + hz);
        var cz = z0;
        while (cz <= z1) : (cz += 1) {
            var cx = x0;
            while (cx <= x1) : (cx += 1) {
                const c = self.center(cx, cz);
                const dx = c[0] - st.x;
                const dz = c[1] - st.z;
                const inside = if (st.circle) dx * dx + dz * dz <= st.half * st.half else @abs(dx) <= st.half and @abs(dz) <= hz;
                if (!inside) continue;
                const i = @as(usize, cz) * self.w + cx;
                if (st.normal) |v| self.cost[i] = merge(self.cost[i], v, self.off_map[i]);
                if (st.warp) |v| self.warp_cost[i] = merge(self.warp_cost[i], v, self.off_map[i]);
            }
        }
    }

    fn merge(old: i32, new: i32, off: bool) i32 {
        if (old == impassable or new == impassable) return impassable;
        return if (off) @max(old, new) else new;
    }

    fn grow(first: *bool, min_x: *f32, min_z: *f32, max_x: *f32, max_z: *f32, x: f32, z: f32) void {
        if (first.*) {
            min_x.* = x;
            max_x.* = x;
            min_z.* = z;
            max_z.* = z;
            first.* = false;
        }
        min_x.* = @min(min_x.*, x);
        min_z.* = @min(min_z.*, z);
        max_x.* = @max(max_x.*, x);
        max_z.* = @max(max_z.*, z);
    }

    pub fn deinit(self: *Grid) void {
        self.gpa.free(self.cost);
        self.gpa.free(self.warp_cost);
        self.gpa.free(self.off_map);
        self.gpa.free(self.obstacles);
    }

    fn cellX(self: *const Grid, x: f32) u32 {
        const c: i64 = @intFromFloat(@floor((x - self.origin_x) / cell));
        return @intCast(std.math.clamp(c, 0, @as(i64, self.w) - 1));
    }

    fn cellZ(self: *const Grid, z: f32) u32 {
        const c: i64 = @intFromFloat(@floor((z - self.origin_z) / cell));
        return @intCast(std.math.clamp(c, 0, @as(i64, self.h) - 1));
    }

    fn center(self: *const Grid, cx: u32, cz: u32) [2]f32 {
        return .{ self.origin_x + (@as(f32, @floatFromInt(cx)) + 0.5) * cell, self.origin_z + (@as(f32, @floatFromInt(cz)) + 0.5) * cell };
    }

    fn cellAt(self: *const Grid, x: f32, z: f32) u32 {
        return self.cellZ(z) * self.w + self.cellX(x);
    }

    /// The cost map for `move`.
    pub fn layer(self: *const Grid, move: Move) []const i32 {
        return if (move.atWarp()) self.warp_cost else self.cost;
    }

    /// Whether the straight segment a-b stays clear of every solid obstacle.
    pub fn clear(self: *const Grid, ax: f32, az: f32, bx: f32, bz: f32) bool {
        for (self.obstacles) |o| {
            if (o.radius <= 0 or o.sphere) continue;
            if (segmentDistance(o.x, o.z, ax, az, bx, bz) < o.radius) return false;
        }
        return true;
    }

    /// Whether a ship of bounding radius `extra` at (x, z) is in a no-warp
    /// zone (cHoverCraftControlBase::mPreWarpCheck 0x4b3b30: distance up
    /// to the suppression radius plus the ship's).
    pub fn noWarp(self: *const Grid, x: f32, z: f32, extra: f32) bool {
        for (self.obstacles) |o| {
            if (o.dewarp <= 0) continue;
            const dx = x - o.x;
            const dz = z - o.z;
            const r = o.dewarp + extra;
            if (dx * dx + dz * dz <= r * r) return true;
        }
        return false;
    }

    /// Pushes a point out of solid obstacles (by `extra` more).
    pub fn pushOut(self: *const Grid, p: *[3]f32, extra: f32) void {
        for (self.obstacles) |o| {
            if (o.radius <= 0) continue;
            var r = o.radius + extra;
            if (o.sphere) {
                // Out to the sphere's width at the ship's height.
                const dy = p[1] - o.y;
                if (dy * dy >= r * r) continue;
                r = @sqrt(r * r - dy * dy);
            }
            const dx = p[0] - o.x;
            const dz = p[2] - o.z;
            const d2 = dx * dx + dz * dz;
            if (d2 >= r * r) continue;
            const d = @sqrt(d2);
            if (d < 1e-3) {
                p[0] = o.x + r;
            } else {
                p[0] = o.x + dx / d * r;
                p[2] = o.z + dz / d * r;
            }
        }
    }

    /// The cheapest route from `from` to `to` for `move` (excluding `from`,
    /// ending at `to`, or at the nearest passable cell if `to` is in an
    /// impassable one); empty if there is none. The whole map is known,
    /// seen or not. Each step costs its length times the mean cost of the
    /// two cells (QuadTree::Compute_Transition_Cost 0x4124f0), so ships go
    /// through costly areas (nebulae, no-warp zones when at warp, the rim
    /// of asteroid belts, off the map) only when going around costs more.
    pub fn path(self: *const Grid, gpa: Allocator, from: [3]f32, to: [3]f32, move: Move) ![][3]f32 {
        var out: std.ArrayList([3]f32) = .empty;
        errdefer out.deinit(gpa);
        const costs = self.layer(move);
        const n = @as(usize, self.w) * self.h;
        const start: u32 = self.cellAt(from[0], from[2]);
        var goal: u32 = self.cellAt(to[0], to[2]);
        const goal_blocked = costs[goal] == impassable;
        if (goal_blocked) goal = self.nearestPassable(costs, goal) orelse return out.toOwnedSlice(gpa);
        const end: [2]f32 = if (goal_blocked) self.center(goal % self.w, goal / self.w) else .{ to[0], to[2] };

        // A straight line over uniform ground is the cheapest route.
        if (self.uniformLine(costs, from[0], from[2], end[0], end[1])) {
            try out.append(gpa, .{ end[0], to[1], end[1] });
            return out.toOwnedSlice(gpa);
        }

        const g_cost = try gpa.alloc(f32, n);
        defer gpa.free(g_cost);
        const parent = try gpa.alloc(u32, n);
        defer gpa.free(parent);
        @memset(g_cost, std.math.inf(f32));
        const est = @as(f32, @floatFromInt(self.min_cost[@intFromBool(move.atWarp())])) / 100;

        const Node = struct { f: f32, g: f32, i: u32 };
        const Ctx = struct {
            fn order(_: void, a: Node, b: Node) std.math.Order {
                if (a.f != b.f) return std.math.order(a.f, b.f);
                return std.math.order(a.i, b.i);
            }
        };
        var open: std.PriorityQueue(Node, void, Ctx.order) = .empty;
        defer open.deinit(gpa);
        g_cost[start] = 0;
        parent[start] = start;
        try open.push(gpa, .{ .f = self.dist(start, goal) * est, .g = 0, .i = start });
        var found = false;
        while (open.pop()) |cur| {
            if (cur.g != g_cost[cur.i]) continue;
            if (cur.i == goal) {
                found = true;
                break;
            }
            const cx: i64 = cur.i % self.w;
            const cz: i64 = cur.i / self.w;
            // The start cell may be impassable (a ship on an edge).
            const here = stepCost(costs[cur.i]);
            const dirs = [_][3]i64{ .{ 1, 0, 10 }, .{ -1, 0, 10 }, .{ 0, 1, 10 }, .{ 0, -1, 10 }, .{ 1, 1, 14 }, .{ 1, -1, 14 }, .{ -1, 1, 14 }, .{ -1, -1, 14 } };
            for (dirs) |d| {
                const nx = cx + d[0];
                const nz = cz + d[1];
                if (nx < 0 or nz < 0 or nx >= self.w or nz >= self.h) continue;
                const ni: u32 = @intCast(nz * self.w + nx);
                if (costs[ni] == impassable) continue;
                // No corner cutting past impassable cells.
                if (d[2] == 14 and (costs[@intCast(cz * self.w + nx)] == impassable or costs[@intCast(nz * self.w + cx)] == impassable)) continue;
                const len = cell * @as(f32, @floatFromInt(d[2])) / 10;
                const g = cur.g + len * (here + stepCost(costs[ni])) * 0.5;
                if (g < g_cost[ni]) {
                    g_cost[ni] = g;
                    parent[ni] = cur.i;
                    try open.push(gpa, .{ .f = g + self.dist(ni, goal) * est, .g = g, .i = ni });
                }
            }
        }
        if (!found) return out.toOwnedSlice(gpa);

        // Cells from goal back to start, then string-pull: skip ahead to the
        // farthest cell a straight line reaches over passable cells and at
        // no more cost than the cell route.
        var cells: std.ArrayList(u32) = .empty;
        defer cells.deinit(gpa);
        var i = goal;
        while (i != start) : (i = parent[i]) try cells.append(gpa, i);
        std.mem.reverse(u32, cells.items);
        var ax = from[0];
        var az = from[2];
        var ag: f32 = 0;
        var k: usize = 0;
        while (k < cells.items.len) {
            var far = k;
            var j = k + 1;
            while (j < cells.items.len) : (j += 1) {
                const c = if (j == cells.items.len - 1) end else self.center(cells.items[j] % self.w, cells.items[j] / self.w);
                const t = self.lineCost(costs, ax, az, c[0], c[1]) orelse continue;
                // A cell route zigzags, and a straight line along a costly
                // area's stepped edge clips its corners: allow a little.
                if (t > (g_cost[cells.items[j]] - ag) * pull_slack + cell) continue;
                far = j;
            }
            if (far == cells.items.len - 1) break;
            const c = self.center(cells.items[far] % self.w, cells.items[far] / self.w);
            try out.append(gpa, .{ c[0], to[1], c[1] });
            ax = c[0];
            az = c[1];
            ag = g_cost[cells.items[far]];
            k = far + 1;
        }
        try out.append(gpa, .{ end[0], to[1], end[1] });
        return out.toOwnedSlice(gpa);
    }

    /// What the route `path` finds from `from` to `to` costs (length
    /// times cell cost / 100 along each leg), or null when there is none.
    pub fn routeCost(self: *const Grid, gpa: Allocator, from: [3]f32, to: [3]f32, move: Move) !?f32 {
        const pts = try self.path(gpa, from, to, move);
        defer gpa.free(pts);
        if (pts.len == 0) return null;
        const costs = self.layer(move);
        var total: f32 = 0;
        var a = from;
        for (pts) |b| {
            const dx = b[0] - a[0];
            const dz = b[2] - a[2];
            total += self.lineCost(costs, a[0], a[2], b[0], b[2]) orelse @sqrt(dx * dx + dz * dz) * 3;
            a = b;
        }
        return total;
    }

    /// How much more than the cell route a straightened leg may cost.
    const pull_slack: f32 = 1.1;

    fn stepCost(c: i32) f32 {
        // Only the start cell can be impassable here: leave it at once.
        return if (c == impassable) 1 else @as(f32, @floatFromInt(c)) / 100;
    }

    fn dist(self: *const Grid, a: u32, b: u32) f32 {
        const ca = self.center(a % self.w, a / self.w);
        const cb = self.center(b % self.w, b / self.w);
        const dx = ca[0] - cb[0];
        const dz = ca[1] - cb[1];
        return @sqrt(dx * dx + dz * dz);
    }

    /// The cost of the straight segment (sampled every half cell); null if
    /// it crosses an impassable cell (other than where it starts).
    fn lineCost(self: *const Grid, costs: []const i32, ax: f32, az: f32, bx: f32, bz: f32) ?f32 {
        const dx = bx - ax;
        const dz = bz - az;
        const len = @sqrt(dx * dx + dz * dz);
        const steps: usize = @max(@as(usize, @intFromFloat(@ceil(len / (cell * 0.5)))), 1);
        const step = len / @as(f32, @floatFromInt(steps));
        const first = self.cellAt(ax, az);
        var t: f32 = 0;
        for (0..steps) |k| {
            const f = (@as(f32, @floatFromInt(k)) + 0.5) / @as(f32, @floatFromInt(steps));
            const i = self.cellAt(ax + dx * f, az + dz * f);
            if (costs[i] == impassable and i != first) return null;
            t += step * stepCost(costs[i]);
        }
        return t;
    }

    /// Whether every cell along the segment has the same passable cost.
    fn uniformLine(self: *const Grid, costs: []const i32, ax: f32, az: f32, bx: f32, bz: f32) bool {
        const dx = bx - ax;
        const dz = bz - az;
        const len = @sqrt(dx * dx + dz * dz);
        const steps: usize = @max(@as(usize, @intFromFloat(@ceil(len / (cell * 0.5)))), 1);
        const c0 = costs[self.cellAt(ax, az)];
        if (c0 == impassable) return false;
        for (0..steps + 1) |k| {
            const f = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(steps));
            if (costs[self.cellAt(ax + dx * f, az + dz * f)] != c0) return false;
        }
        return true;
    }

    fn nearestPassable(self: *const Grid, costs: []const i32, from: u32) ?u32 {
        const fx: i64 = from % self.w;
        const fz: i64 = from / self.w;
        var r: i64 = 1;
        while (r < 200) : (r += 1) {
            var best: ?u32 = null;
            var best_d: i64 = std.math.maxInt(i64);
            var z = fz - r;
            while (z <= fz + r) : (z += 1) {
                var x = fx - r;
                while (x <= fx + r) : (x += 1) {
                    if (x < 0 or z < 0 or x >= self.w or z >= self.h) continue;
                    const i: u32 = @intCast(z * self.w + x);
                    if (costs[i] == impassable) continue;
                    const d = (x - fx) * (x - fx) + (z - fz) * (z - fz);
                    if (d < best_d) {
                        best = i;
                        best_d = d;
                    }
                }
            }
            if (best) |b| return b;
        }
        return null;
    }
};

fn segmentDistance(px: f32, pz: f32, ax: f32, az: f32, bx: f32, bz: f32) f32 {
    const vx = bx - ax;
    const vz = bz - az;
    const len2 = vx * vx + vz * vz;
    var t: f32 = 0;
    if (len2 > 0) t = std.math.clamp(((px - ax) * vx + (pz - az) * vz) / len2, 0, 1);
    const dx = px - (ax + vx * t);
    const dz = pz - (az + vz * t);
    return @sqrt(dx * dx + dz * dz);
}

const testing = std.testing;

fn wallStamps(out: []Stamp) void {
    // An asteroid belt along x = 0 from z = -1000 to 1000.
    const field: types.ObjectType = .{ .odf = "f", .kind = .asteroid, .field_radius = 100 };
    for (out, 0..) |*s, i| {
        var buf: [2]Stamp = undefined;
        const st = stampsFor(&field, .{ 0, 0, @as(f32, @floatFromInt(i)) * 200 - 1000 }, .{}, &buf);
        s.* = st[1];
    }
}

test "path around a wall of asteroid fields" {
    var stamps: [11]Stamp = undefined;
    wallStamps(&stamps);
    var g = try Grid.init(testing.allocator, &.{}, &stamps, &.{}, null, .{});
    defer g.deinit();
    const p = try g.path(testing.allocator, .{ -1000, 0, 0 }, .{ 1000, 0, 0 }, .{});
    defer testing.allocator.free(p);
    try testing.expect(p.len >= 2);
    try testing.expectEqual([3]f32{ 1000, 0, 0 }, p[p.len - 1]);
    // Every leg avoids the impassable wall.
    var a: [3]f32 = .{ -1000, 0, 0 };
    for (p) |b| {
        try testing.expect(g.lineCost(g.cost, a[0], a[2], b[0], b[2]) != null);
        a = b;
    }
    // Open space: one waypoint.
    const q = try g.path(testing.allocator, .{ -1000, 0, 2000 }, .{ 1000, 0, 2000 }, .{});
    defer testing.allocator.free(q);
    try testing.expectEqual(@as(usize, 1), q.len);
}

test "routes stay on the map: a belt reaching the edge is passed on the open side" {
    // A belt from the map's bottom edge (z = 0) up to z = 3000; the map is
    // 0..8000. Going around below it would leave the map.
    var stamps: [16]Stamp = undefined;
    const field: types.ObjectType = .{ .odf = "f", .kind = .asteroid, .field_radius = 200 };
    for (&stamps, 0..) |*s, i| {
        var buf: [2]Stamp = undefined;
        s.* = stampsFor(&field, .{ 4000, 0, @as(f32, @floatFromInt(i)) * 200 }, .{}, &buf)[1];
    }
    const bounds: [2][3]f32 = .{ .{ 0, 0, 0 }, .{ 8000, 0, 8000 } };
    var g = try Grid.init(testing.allocator, &.{}, &stamps, &.{}, bounds, .{});
    defer g.deinit();
    const p = try g.path(testing.allocator, .{ 3000, 0, 500 }, .{ 5000, 0, 500 }, .{});
    defer testing.allocator.free(p);
    try testing.expect(p.len >= 2);
    for (p) |b| {
        try testing.expect(b[2] >= map_margin and b[0] >= map_margin);
    }
    // It goes over the top of the belt.
    var top: f32 = 0;
    for (p) |b| top = @max(top, b[2]);
    try testing.expect(top > 3000);
}

test "no-warp zones and push-out" {
    const obstacles = [_]Obstacle{ .{ .x = 0, .z = 0, .radius = 100, .dewarp = 500 }, .{ .x = 3000, .z = 0, .radius = 0, .dewarp = 300 } };
    var g = try Grid.init(testing.allocator, &obstacles, &.{}, &.{}, null, .{});
    defer g.deinit();
    try testing.expect(g.noWarp(400, 0, 0));
    try testing.expect(g.noWarp(3100, 0, 0));
    try testing.expect(!g.noWarp(1500, 0, 0));
    try testing.expect(!g.noWarp(550, 0, 0));
    try testing.expect(g.noWarp(550, 0, 60));
    var p: [3]f32 = .{ 50, 0, 0 };
    g.pushOut(&p, 10);
    try testing.expectApproxEqAbs(@as(f32, 110), p[0], 0.01);
}

test "deep space: planets are spheres ships pass above and below" {
    const obstacles = [_]Obstacle{.{ .x = 0, .z = 0, .radius = 100, .dewarp = 0, .sphere = true, .y = 0 }};
    var g = try Grid.init(testing.allocator, &obstacles, &.{}, &.{}, null, .{});
    defer g.deinit();
    // Paths may cross it.
    try testing.expect(g.clear(-500, 0, 500, 0));
    // Above it: left alone; at 60 up: out to its width there (80).
    var above: [3]f32 = .{ 10, 150, 0 };
    g.pushOut(&above, 0);
    try testing.expectEqual(@as(f32, 10), above[0]);
    var side: [3]f32 = .{ 10, 60, 0 };
    g.pushOut(&side, 0);
    try testing.expectApproxEqAbs(@as(f32, 80), side[0], 0.01);
}

fn pathLength(from: [3]f32, pts: []const [3]f32) f32 {
    var a = from;
    var len: f32 = 0;
    for (pts) |b| {
        len += @sqrt((b[0] - a[0]) * (b[0] - a[0]) + (b[2] - a[2]) * (b[2] - a[2]));
        a = b;
    }
    return len;
}

test "at warp, planets' no-warp zones are costly; at impulse they are not" {
    const planet: types.ObjectType = .{ .odf = "p", .kind = .planet, .radius = 200 };
    var buf: [2]Stamp = undefined;
    const deep = stampsFor(&planet, .{ 0, 0, 0 }, .{ .deep_space = true }, &buf);
    try testing.expectEqual(@as(?i32, 400), deep[0].normal);
    try testing.expectEqual(@as(?i32, 400), deep[0].warp);
    const st = stampsFor(&planet, .{ 0, 0, 0 }, .{}, &buf);
    var g = try Grid.init(testing.allocator, &.{}, st, &.{ .{ -6000, 0, 0 }, .{ 6000, 0, 0 } }, null, .{});
    defer g.deinit();
    const from: [3]f32 = .{ -4000, 0, 300 };
    const to: [3]f32 = .{ 4000, 0, 300 };
    // Impulse: only the planet's body is in the way.
    const slow = try g.path(testing.allocator, from, to, .{ .impulse = 100 });
    defer testing.allocator.free(slow);
    try testing.expect(pathLength(from, slow) < 8200);
    // Warp: the zone (radius 1000 + 80) costs 4x, so the route skirts it.
    const fast = try g.path(testing.allocator, from, to, .{ .impulse = 100, .warp = 1000 });
    defer testing.allocator.free(fast);
    var a = from;
    for (fast) |b| {
        for (0..20) |k| {
            const f = @as(f32, @floatFromInt(k)) / 19;
            const x = a[0] + (b[0] - a[0]) * f;
            const z = a[2] + (b[2] - a[2]) * f;
            try testing.expect(@sqrt(x * x + z * z) > 950);
        }
        a = b;
    }
}

test "nebulae cost what their class says" {
    const cheap: types.ObjectType = .{ .odf = "m", .kind = .nebula, .effect_radius = 300, .nebula = .{ .pathing_cost = 2 } };
    const dear: types.ObjectType = .{ .odf = "r", .kind = .nebula, .effect_radius = 300, .nebula = .{ .pathing_cost = 2000 } };
    const off: types.ObjectType = .{ .odf = "g", .kind = .nebula, .effect_radius = 300, .nebula = .{ .pathing_cost = 2000, .add_to_path_planner = false } };
    var stamps: [3]Stamp = undefined;
    var buf: [2]Stamp = undefined;
    stamps[0] = stampsFor(&cheap, .{ 0, 0, 0 }, .{}, &buf)[0];
    stamps[1] = stampsFor(&dear, .{ 0, 0, 3000 }, .{}, &buf)[0];
    try testing.expectEqual(@as(usize, 0), stampsFor(&off, .{ 0, 0, 6000 }, .{}, &buf).len);
    stamps[2] = stamps[1];
    var g = try Grid.init(testing.allocator, &.{}, stamps[0..2], &.{ .{ -3000, 0, -3000 }, .{ 3000, 0, 6000 } }, null, .{});
    defer g.deinit();
    try testing.expectEqual(@as(i32, 2), g.cost[g.cellAt(0, 0)]);
    try testing.expectEqual(@as(i32, 2000), g.cost[g.cellAt(0, 3000)]);
    try testing.expectEqual(@as(i32, 400), g.warp_cost[g.cellAt(0, 3000)]);
    // Around the costly nebula, not through it.
    const p = try g.path(testing.allocator, .{ -1500, 0, 3000 }, .{ 1500, 0, 3000 }, .{});
    defer testing.allocator.free(p);
    try testing.expect(p.len >= 2);
    // Into it when that is the destination.
    const q = try g.path(testing.allocator, .{ -1500, 0, 3000 }, .{ 0, 0, 3000 }, .{});
    defer testing.allocator.free(q);
    try testing.expectEqual([3]f32{ 0, 0, 3000 }, q[q.len - 1]);
}
