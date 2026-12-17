//! A computer player's strategic maps, as the original's Strategic_Map
//! (docs/re/ai.md, "Strategic maps"). The map is cut into square cells of
//! `resolution` units (strategic_AI_config.txt: 800); a position's cell is
//! row = (top − z) / res, column = (x − left) / res, both truncated.
//!
//! - Death differential (Strategic_Map +0xc8): when a craft dies
//!   (LogDeadUnit 0x427ab0) its maximum shields are taken off its own
//!   team's and its allies' cells and added to its enemies'. Every map
//!   update moves each cell toward 0 by the AIP's `danger_diminishment`
//!   (Update_Death_Differential 0x426c40).
//! - Threat (+0xd4): health × `attackPower` of every craft that is not
//!   ours or an ally's (Update_Threat_Map_From_Unit 0x42a4c0), spread
//!   `relaxation_cycles` times to the neighbours at × `relaxation_coefficient`
//!   (÷ 1.41 diagonally); values under 25 become 0 (Relax_Threats 0x429560).
//! - Intrinsic value (+0xd8) and enemy craft (+0xdc): `intrinsicValue` and
//!   the count of non-starbase crafts of other teams (team 0 left out).
//! - Empire and enemy empire: starbases per cell (`is_starbase`), with the
//!   chessboard distance to the nearest one (Grassfire::Xform 0x42b250).
//! - Explored (+0xcc): cells where the team's crafts have been, with the
//!   distance to the nearest explored cell.
//!
//! Updated every `recompute_strategy_period` AI rounds, on the round equal
//! to the team (AI_Team::Process_Team_AI 0x41edf0).

const std = @import("std");
const world_mod = @import("world.zig");
const World = world_mod.World;
const Entity = world_mod.Entity;
const types = @import("types.zig");

pub const resolution: f32 = 800;
/// The threat relaxation cut-off.
const threat_floor: f32 = 25;

pub const Settings = struct {
    danger_diminishment: f64 = 1,
    relaxation_coefficient: f64 = 0.8,
    relaxation_cycles: i32 = 2,
};

pub const Map = struct {
    gpa: std.mem.Allocator,
    rows: usize,
    cols: usize,
    left: f32,
    top: f32,
    death: []f64,
    threat: []f32,
    scratch: []f32,
    intrinsic: []f64,
    enemy_craft: []f64,
    empire: []i32,
    enemy_empire: []i32,
    to_empire: []i32,
    to_enemy: []i32,
    explored: []i32,
    to_explored: []i32,
    /// resources_map: objects with resources left per cell
    /// (Update_Resources_Map 0x427200).
    resources: []f32,
    /// +0xd0: explore fleets that failed to get there
    /// (AddAnExplorationFailure).
    explore_failures: []i32,
    /// +0xc4: when each cell last sent a distress call (game seconds;
    /// Set_Distress_Call 0x427970), -1e5 for never
    /// (Get_Last_Distress_Call 0x4278b0).
    distress: []f32,
    /// +0xa0: the largest threat in a cell.
    max_threat: f64 = 0,
    /// +0x7c/+0x80/+0x84: the visible craft standing in the cell with the
    /// most threat, and that cell's threat.
    threat_pos: [2]f32 = .{ 0, 0 },
    threat_seen: f32 = 0,
    /// +0x30: all threat; +0x38: threat over our starbases per cell (at
    /// least 0.5).
    overall_threat: f64 = 0,
    weighted_threat: f32 = 0,
    /// +0x54: 5 when the overall threat is under 0.01, else 10.
    power_ratio: f32 = 5,
    /// +0x48/+0x4c: our and the enemies' starbases.
    our_stations: i32 = 0,
    enemy_stations: i32 = 0,
    /// +0x50: the explored share of the cells.
    explored_share: f32 = 0,
    /// +0xa8/+0xb0: the death map's largest and smallest values.
    death_max: f64 = 0,
    death_min: f64 = 0,
    /// +0x64/+0x68/+0x6c: the cell with the most enemy starbases.
    enemy_base_cell: [2]usize = .{ 0, 0 },
    enemy_base_count: i32 = 0,

    pub fn init(gpa: std.mem.Allocator, bounds: [2][3]f32) !Map {
        const w = @max(bounds[1][0] - bounds[0][0], 1);
        const d = @max(bounds[1][2] - bounds[0][2], 1);
        const cols: usize = @intFromFloat(@ceil(w / resolution));
        const rows: usize = @intFromFloat(@ceil(d / resolution));
        const n = rows * cols;
        const m: Map = .{
            .gpa = gpa,
            .rows = rows,
            .cols = cols,
            .left = bounds[0][0],
            .top = bounds[1][2],
            .death = try gpa.alloc(f64, n),
            .threat = try gpa.alloc(f32, n),
            .scratch = try gpa.alloc(f32, n),
            .intrinsic = try gpa.alloc(f64, n),
            .enemy_craft = try gpa.alloc(f64, n),
            .empire = try gpa.alloc(i32, n),
            .enemy_empire = try gpa.alloc(i32, n),
            .to_empire = try gpa.alloc(i32, n),
            .to_enemy = try gpa.alloc(i32, n),
            .explored = try gpa.alloc(i32, n),
            .to_explored = try gpa.alloc(i32, n),
            .resources = try gpa.alloc(f32, n),
            .explore_failures = try gpa.alloc(i32, n),
            .distress = try gpa.alloc(f32, n),
        };
        @memset(m.distress, -1e5);
        @memset(m.resources, 0);
        @memset(m.explore_failures, 0);
        @memset(m.death, 0);
        @memset(m.threat, 0);
        @memset(m.scratch, 0);
        @memset(m.intrinsic, 0);
        @memset(m.enemy_craft, 0);
        @memset(m.empire, 0);
        @memset(m.enemy_empire, 0);
        @memset(m.to_empire, 0);
        @memset(m.to_enemy, 0);
        @memset(m.explored, 0);
        @memset(m.to_explored, 0);
        return m;
    }

    pub fn deinit(m: *Map) void {
        for ([_][]i32{ m.empire, m.enemy_empire, m.to_empire, m.to_enemy, m.explored, m.to_explored, m.explore_failures }) |s| m.gpa.free(s);
        m.gpa.free(m.resources);
        m.gpa.free(m.distress);
        m.gpa.free(m.death);
        m.gpa.free(m.threat);
        m.gpa.free(m.scratch);
        m.gpa.free(m.intrinsic);
        m.gpa.free(m.enemy_craft);
    }

    /// The cell of a position, unclamped (may be off the map).
    pub fn cellRaw(m: *const Map, p: [3]f32) [2]i64 {
        const z: f32 = @trunc(p[2]);
        const x: f32 = @trunc(p[0]);
        return .{ @intFromFloat(@trunc((m.top - z) / resolution)), @intFromFloat(@trunc((x - m.left) / resolution)) };
    }

    /// The cell of a position, or null off the map.
    pub fn cell(m: *const Map, p: [3]f32) ?usize {
        const rc = m.cellRaw(p);
        if (rc[0] < 0 or rc[1] < 0 or rc[0] >= m.rows or rc[1] >= m.cols) return null;
        return @as(usize, @intCast(rc[0])) * m.cols + @as(usize, @intCast(rc[1]));
    }

    /// The cell of a position, clamped to the map.
    pub fn cellClamped(m: *const Map, p: [3]f32) usize {
        const rc = m.cellRaw(p);
        const r: usize = @intCast(std.math.clamp(rc[0], 0, @as(i64, @intCast(m.rows)) - 1));
        const c: usize = @intCast(std.math.clamp(rc[1], 0, @as(i64, @intCast(m.cols)) - 1));
        return r * m.cols + c;
    }

    /// The centre of a cell.
    pub fn centre(m: *const Map, i: usize, y: f32) [3]f32 {
        const r: f32 = @floatFromInt(i / m.cols);
        const c: f32 = @floatFromInt(i % m.cols);
        return .{ m.left + (c + 0.5) * resolution, y, m.top - (r + 0.5) * resolution };
    }

    pub fn deathAt(m: *const Map, p: [3]f32) f64 {
        return m.death[m.cellClamped(p)];
    }

    pub fn threatAt(m: *const Map, p: [3]f32) f32 {
        return m.threat[m.cellClamped(p)];
    }

    pub fn exploredAt(m: *const Map, p: [3]f32) bool {
        const i = m.cell(p) orelse return true;
        return m.explored[i] != 0;
    }

    /// The danger at a place as the base building weighs it: the death
    /// differential when negative, × 0.0005, less 0.01 × the threat.
    pub fn danger(m: *const Map, p: [3]f32) f32 {
        const d = m.deathAt(p);
        const dd: f32 = if (d < 0) @floatCast(d * 0.0005) else 0;
        return dd - m.threatAt(p) * 0.01;
    }

    pub fn markExplored(m: *Map, p: [3]f32) void {
        if (m.cell(p)) |i| m.explored[i] = 1;
    }
};

/// The maximum shields of a craft (Craft +0x1cc), its class's
/// `maxShields`, which defaults to `maxHealth`.
fn maxShields(e: *const Entity) f32 {
    if (e.max_shields > 0) return e.max_shields;
    return if (e.object_type) |t| t.max_health else 0;
}

/// Strategic_Map::LogDeadUnit: `dead` died; every computer player's death
/// map takes it in.
pub fn logDeath(w: *World, dead: *const Entity) void {
    if (dead.team < 0 or dead.team >= w.ai.len) return;
    const v: f64 = maxShields(dead);
    const dt: usize = @intCast(dead.team);
    for (w.strategic, 0..) |maybe, team| {
        const m = maybe orelse continue;
        const i = m.cell(dead.position) orelse continue;
        if (team == dt or w.allied[team][dt]) {
            m.death[i] -= v;
        } else if (dt != 0) {
            m.death[i] += v;
        }
    }
}

fn notOurs(w: *const World, team: usize, e: *const Entity) bool {
    if (e.team == team) return false;
    // A derelict is no threat (Ship_Cluster::Add_Ship_To_Cluster).
    if (e.crewless()) return false;
    if (e.team < 0 or e.team >= w.ai.len) return true;
    return !w.allied[team][@intCast(e.team)];
}

/// Update_Maps_From_Units and what Process_Team_AI does with it.
pub fn update(w: *World, m: *Map, team: usize, s: Settings) void {
    // Update_Resources_Map: each object with resources left counts once in
    // its cell (clamped to the map).
    @memset(m.resources, 0);
    for (w.entities.items) |*e| {
        if (!e.alive) continue;
        const t = e.object_type orelse continue;
        const r = t.resource orelse continue;
        var left: f32 = 0;
        for (r.amounts, e.left) |a, l| {
            if (a > 0) left += if (r.infinite) 1 else l;
        }
        if (left > 0) m.resources[m.cellClamped(e.position)] += 1;
    }
    @memset(m.threat, 0);
    @memset(m.intrinsic, 0);
    @memset(m.enemy_craft, 0);
    @memset(m.empire, 0);
    @memset(m.enemy_empire, 0);
    m.threat_seen = 0;
    m.our_stations = 0;
    m.enemy_stations = 0;
    const bit = @as(u16, 1) << @intCast(team);
    for (w.entities.items) |*e| {
        if (!e.alive) continue;
        const t = e.object_type orelse continue;
        if (m.cell(e.position) == null) continue;
        const i = m.cellClamped(e.position);
        if (notOurs(w, team, e)) {
            // Update_Threat_Map_From_Unit.
            m.threat[i] += e.health * t.attack_power;
            if (e.seen & bit != 0 and m.threat[i] > m.threat_seen) {
                m.threat_seen = m.threat[i];
                m.threat_pos = .{ e.position[0], e.position[2] };
            }
            if (e.team != 0) {
                // Update_Intrinsic_Value_Map_From_Unit.
                m.intrinsic[i] += t.intrinsic_value;
                if (t.kind != .starbase) m.enemy_craft[i] += 1;
                // Update_Enemy_Empire_Map_From_Unit.
                if (t.kind == .starbase) {
                    m.enemy_empire[i] += 1;
                    m.enemy_stations += 1;
                }
            }
        } else if (e.team == team) {
            if (t.kind == .starbase) {
                m.empire[i] += 1;
                m.our_stations += 1;
            }
            // CraftProcess::Do_Timestep: where our crafts are is explored.
            m.markExplored(e.position);
        }
    }
    m.max_threat = 0;
    for (m.threat) |v| m.max_threat = @max(m.max_threat, v);
    relaxThreats(m, s);
    overallThreat(m);
    m.power_ratio = if (m.overall_threat < 0.01) 5 else 10;
    grassfire(m, m.empire, m.to_empire);
    grassfire(m, m.enemy_empire, m.to_enemy);
    // Update_Explored_Territory.
    var n: usize = 0;
    for (m.explored) |v| {
        if (v != 0) n += 1;
    }
    m.explored_share = @as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(m.explored.len));
    grassfire(m, m.explored, m.to_explored);
    diminishDeath(m, s.danger_diminishment);
    // The cell with the most enemy starbases.
    m.enemy_base_count = 0;
    m.enemy_base_cell = .{ 0, 0 };
    for (m.enemy_empire, 0..) |v, i| if (v > m.enemy_base_count) {
        m.enemy_base_count = v;
        m.enemy_base_cell = .{ i / m.cols, i % m.cols };
    };
}

/// Relax_Threats: each pass, every cell over 25 raises its neighbours to
/// its value × the coefficient (÷ 1.41 diagonally); results under 25
/// become 0.
fn relaxThreats(m: *Map, s: Settings) void {
    if (s.relaxation_cycles <= 0) return;
    const coef: f32 = @floatCast(s.relaxation_coefficient);
    var src = m.threat;
    var dst = m.scratch;
    @memcpy(dst, src);
    var cycle: i32 = 0;
    while (cycle < s.relaxation_cycles) : (cycle += 1) {
        for (0..m.rows) |r| for (0..m.cols) |c| {
            const v = src[r * m.cols + c];
            if (!(v > threat_floor)) continue;
            const ri: i64 = @intCast(r);
            const ci: i64 = @intCast(c);
            const nbrs = [_][3]i64{ .{ -1, 0, 0 }, .{ 1, 0, 0 }, .{ 0, -1, 0 }, .{ 0, 1, 0 }, .{ -1, -1, 1 }, .{ -1, 1, 1 }, .{ 1, -1, 1 }, .{ 1, 1, 1 } };
            for (nbrs) |d| {
                const nr = ri + d[0];
                const nc = ci + d[1];
                if (nr < 0 or nc < 0 or nr >= m.rows or nc >= m.cols) continue;
                const j: usize = @intCast(nr * @as(i64, @intCast(m.cols)) + nc);
                const spread = if (d[2] == 1) v * coef / 1.41 else v * coef;
                var out = @max(dst[j], spread);
                if (out < threat_floor) out = 0;
                dst[j] = out;
            }
        };
        const tmp = src;
        src = dst;
        dst = tmp;
    }
    // The last result is the threat map.
    if (src.ptr != m.threat.ptr) {
        m.scratch = m.threat;
        m.threat = src;
    }
}

/// Update_Overall_Threat (0x426f50).
fn overallThreat(m: *Map) void {
    m.overall_threat = 0;
    m.weighted_threat = 0;
    for (m.threat, m.empire) |t, e| {
        var f: f32 = @floatFromInt(e);
        if (f < 0.4999) f = 0.5;
        m.overall_threat += t;
        m.weighted_threat += t / f;
    }
}

/// Update_Death_Differential: each cell toward 0 by `d`; the extremes.
fn diminishDeath(m: *Map, d: f64) void {
    var hi: f64 = -1;
    var lo: f64 = 999999;
    for (m.death) |*v| {
        if (@abs(v.*) <= d) v.* = 0 else if (v.* > 0) v.* -= d else v.* += d;
        hi = @max(hi, v.*);
        lo = @min(lo, v.*);
    }
    m.death_max = hi;
    m.death_min = lo;
}

/// Grassfire::Xform with 8-connectivity: the chessboard distance from each
/// cell to the nearest non-zero cell of `src`, at most max(rows, cols)+1.
fn grassfire(m: *const Map, src: []const i32, out: []i32) void {
    const cap: i32 = @intCast(@max(m.rows, m.cols) + 1);
    for (src, out) |v, *o| o.* = if (v != 0) 0 else cap;
    // Forward and backward passes of the chamfer transform (unit steps).
    for (0..m.rows) |r| for (0..m.cols) |c| {
        const i = r * m.cols + c;
        var best = out[i];
        if (r > 0) {
            best = @min(best, out[i - m.cols] + 1);
            if (c > 0) best = @min(best, out[i - m.cols - 1] + 1);
            if (c + 1 < m.cols) best = @min(best, out[i - m.cols + 1] + 1);
        }
        if (c > 0) best = @min(best, out[i - 1] + 1);
        out[i] = best;
    };
    var r = m.rows;
    while (r > 0) {
        r -= 1;
        var c = m.cols;
        while (c > 0) {
            c -= 1;
            const i = r * m.cols + c;
            var best = out[i];
            if (r + 1 < m.rows) {
                best = @min(best, out[i + m.cols] + 1);
                if (c > 0) best = @min(best, out[i + m.cols - 1] + 1);
                if (c + 1 < m.cols) best = @min(best, out[i + m.cols + 1] + 1);
            }
            if (c + 1 < m.cols) best = @min(best, out[i + 1] + 1);
            out[i] = @min(best, cap);
        }
    }
}

const testing = std.testing;

test "strategic map: cells, deaths, threat relaxation and distances" {
    var m = try Map.init(testing.allocator, .{ .{ 0, 0, 0 }, .{ 4000, 0, 4000 } });
    defer m.deinit();
    try testing.expectEqual(@as(usize, 5), m.rows);
    try testing.expectEqual(@as(usize, 5), m.cols);
    // Row from the top edge, column from the left.
    try testing.expectEqual(@as(?usize, 0), m.cell(.{ 10, 0, 3990 }));
    try testing.expectEqual(@as(?usize, 4 * 5 + 1), m.cell(.{ 900, 0, 10 }));
    // Truncation toward zero: just off the left edge still counts as
    // column 0, as in the game.
    try testing.expectEqual(@as(?usize, 20), m.cell(.{ -10, 0, 10 }));
    try testing.expectEqual(@as(?usize, null), m.cell(.{ -900, 0, 10 }));
    // Death toward 0 by the diminishment.
    m.death[3] = -2.5;
    m.death[4] = 0.5;
    diminishDeath(&m, 1);
    try testing.expectEqual(@as(f64, -1.5), m.death[3]);
    try testing.expectEqual(@as(f64, 0), m.death[4]);
    // One cell of 100 threat, two passes at 0.5: 50 next to it, 35.46
    // diagonally; the second pass spreads 50 to 25 (kept) and 35.46 on.
    m.threat[12] = 100;
    relaxThreats(&m, .{ .relaxation_coefficient = 0.5, .relaxation_cycles = 2 });
    try testing.expectEqual(@as(f32, 100), m.threat[12]);
    try testing.expectEqual(@as(f32, 50), m.threat[7]);
    try testing.expectApproxEqAbs(@as(f32, 35.46), m.threat[6], 0.01);
    try testing.expectEqual(@as(f32, 25), m.threat[2]);
    try testing.expectEqual(@as(f32, 0), m.threat[0]);
    // Chessboard distance to the one starbase cell.
    m.empire[0] = 1;
    grassfire(&m, m.empire, m.to_empire);
    try testing.expectEqual(@as(i32, 0), m.to_empire[0]);
    try testing.expectEqual(@as(i32, 4), m.to_empire[24]);
    try testing.expectEqual(@as(i32, 2), m.to_empire[2 * 5 + 1]);
}
