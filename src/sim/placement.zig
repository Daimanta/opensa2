//! Station placement (the original's Station_Placement, g_station_placement
//! 0x738a60): a grid of STATION_PLACEMENT_GRID_SIZE cells over the map in
//! which objects block the cells under their footprints, and the test a
//! station's footprint must pass to be built (docs/re/placement.md).

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");

pub const Config = struct {
    /// STATION_PLACEMENT_GRID_SIZE.
    grid_size: f32 = 50,
    /// MAP_EDGE_BUFFER: footprints keep this far inside the map.
    edge_buffer: f32 = 100,
};

/// An axis-aligned rectangle on the ground plane (game x and z).
pub const Rect = struct {
    x0: f32,
    z0: f32,
    x1: f32,
    z1: f32,

    pub fn grow(self: Rect, by: f32) Rect {
        return .{ .x0 = self.x0 - by, .z0 = self.z0 - by, .x1 = self.x1 + by, .z1 = self.z1 + by };
    }

    fn square(x: f32, z: f32, half: f32) Rect {
        return .{ .x0 = x - half, .z0 = z - half, .x1 = x + half, .z1 = z + half };
    }
};

/// The footprint of type `t` at `p` (CraftClass::GetFootprint 0x4c0240):
/// its model's box with the side buffers, without `footprintBuffer`.
pub fn footprint(t: *const types.ObjectType, p: [3]f32) Rect {
    var b = t.box;
    // Without size data: a square of the bounding radius.
    if (b[0] == 0 and b[1] == 0 and b[2] == 0 and b[3] == 0) b = .{ -t.radius, t.radius, -t.radius, t.radius };
    return .{
        .x0 = p[0] + b[0] - t.side_buffers[0],
        .x1 = p[0] + b[1] + t.side_buffers[1],
        .z0 = p[2] + b[2] - t.side_buffers[2],
        .z1 = p[2] + b[3] + t.side_buffers[3],
    };
}

/// The cells object `t` at `p` blocks for station placement, if any
/// (the block margins Path_Planner::Add_Rectangle passes to
/// Station_Placement::Block_Placement): stations and moons their footprint
/// grown by `footprintBuffer` (CraftClass::AddToPathPlanners 0x4c0e40);
/// planets a square of 1.1 times their radius; asteroid fields their
/// `fieldRadius`; nebulae on the path planner their `effectRadius`;
/// wormholes their bounding radius. Black holes block nothing.
pub fn blockFor(t: *const types.ObjectType, p: [3]f32) ?Rect {
    if (types.isStation(t.kind) or t.resource != null) return footprint(t, p).grow(t.footprint_buffer);
    return switch (t.kind) {
        .planet => if (t.radius > 0) Rect.square(p[0], p[2], t.radius * 1.1) else null,
        .asteroid => if (t.field_radius > 0) Rect.square(p[0], p[2], t.field_radius) else if (t.radius > 0) Rect.square(p[0], p[2], t.radius) else null,
        .nebula => if (t.nebula) |n| (if (n.add_to_path_planner and t.effect_radius > 0) Rect.square(p[0], p[2], t.effect_radius) else null) else null,
        .wormhole => if (t.radius > 0) Rect.square(p[0], p[2], t.radius) else null,
        else => null,
    };
}

/// The blocked cells of a map.
pub const Grid = struct {
    gpa: Allocator,
    cfg: Config,
    /// The map's minimum corner (game x and z).
    origin: [2]f32,
    w: u32,
    h: u32,
    blocked: []bool,

    pub fn init(gpa: Allocator, cfg: Config, bounds: [2][3]f32) !Grid {
        const w: u32 = @intFromFloat(@max(@ceil((bounds[1][0] - bounds[0][0]) / cfg.grid_size), 1));
        const h: u32 = @intFromFloat(@max(@ceil((bounds[1][2] - bounds[0][2]) / cfg.grid_size), 1));
        const blocked = try gpa.alloc(bool, @as(usize, w) * h);
        @memset(blocked, false);
        return .{ .gpa = gpa, .cfg = cfg, .origin = .{ bounds[0][0], bounds[0][2] }, .w = w, .h = h, .blocked = blocked };
    }

    pub fn deinit(self: *Grid) void {
        self.gpa.free(self.blocked);
    }

    /// The cell range a rectangle covers (clamped to the map).
    pub fn cells(self: *const Grid, r: Rect) [4]u32 {
        return .{ self.cellX(r.x0), self.cellZ(r.z0), self.cellX(r.x1), self.cellZ(r.z1) };
    }

    fn cellX(self: *const Grid, x: f32) u32 {
        const c: i64 = @intFromFloat(@floor((x - self.origin[0]) / self.cfg.grid_size));
        return @intCast(std.math.clamp(c, 0, @as(i64, self.w) - 1));
    }

    fn cellZ(self: *const Grid, z: f32) u32 {
        const c: i64 = @intFromFloat(@floor((z - self.origin[1]) / self.cfg.grid_size));
        return @intCast(std.math.clamp(c, 0, @as(i64, self.h) - 1));
    }

    /// Station_Placement::Block_Placement (0x494c10).
    pub fn block(self: *Grid, r: Rect) void {
        const c = self.cells(r);
        var z = c[1];
        while (z <= c[3]) : (z += 1) {
            var x = c[0];
            while (x <= c[2]) : (x += 1) self.blocked[@as(usize, z) * self.w + x] = true;
        }
    }

    pub fn isBlocked(self: *const Grid, cx: u32, cz: u32) bool {
        return self.blocked[@as(usize, cz) * self.w + cx];
    }

    /// The minimum corner of cell (cx, cz), game coordinates.
    pub fn cellCorner(self: *const Grid, cx: u32, cz: u32) [2]f32 {
        return .{ self.origin[0] + @as(f32, @floatFromInt(cx)) * self.cfg.grid_size, self.origin[1] + @as(f32, @floatFromInt(cz)) * self.cfg.grid_size };
    }

    /// Station_Placement::Is_Clear_For_Placement (0x494de0): the footprint
    /// grown by its own `footprintBuffer` lies inside the map less
    /// MAP_EDGE_BUFFER and covers no blocked cell.
    pub fn clear(self: *const Grid, r: Rect, buffer: f32, bounds: [2][3]f32) bool {
        const g = r.grow(buffer);
        const e = self.cfg.edge_buffer;
        if (g.x0 <= bounds[0][0] + e or g.z0 <= bounds[0][2] + e) return false;
        if (g.x1 >= bounds[1][0] - e or g.z1 >= bounds[1][2] - e) return false;
        const c = self.cells(g);
        var z = c[1];
        while (z <= c[3]) : (z += 1) {
            var x = c[0];
            while (x <= c[2]) : (x += 1) if (self.isBlocked(x, z)) return false;
        }
        return true;
    }
};

const testing = std.testing;

test "stations block their footprint and buffer; placement needs clear cells" {
    const bounds: [2][3]f32 = .{ .{ 0, -100, 0 }, .{ 4000, 100, 4000 } };
    var g = try Grid.init(testing.allocator, .{}, bounds);
    defer g.deinit();
    const base: types.ObjectType = .{ .odf = "base", .kind = .starbase, .box = .{ -100, 100, -100, 100 }, .footprint_buffer = 50 };
    g.block(blockFor(&base, .{ 2000, 0, 2000 }).?);
    // Cells from 1850 to 2150 are blocked.
    try testing.expect(g.isBlocked(37, 37));
    try testing.expect(!g.isBlocked(35, 35));
    const yard: types.ObjectType = .{ .odf = "yard", .kind = .shipyard, .box = .{ -80, 80, -80, 80 }, .footprint_buffer = 20 };
    // Next to it, both buffers apart: clear; overlapping: not.
    try testing.expect(g.clear(footprint(&yard, .{ 2300, 0, 2000 }), yard.footprint_buffer, bounds));
    try testing.expect(!g.clear(footprint(&yard, .{ 2200, 0, 2000 }), yard.footprint_buffer, bounds));
    // Too near the map's edge.
    try testing.expect(!g.clear(footprint(&yard, .{ 150, 0, 2000 }), yard.footprint_buffer, bounds));
    // Planets block 1.1 times their radius; black holes nothing.
    const planet: types.ObjectType = .{ .odf = "p", .kind = .planet, .radius = 300 };
    const r = blockFor(&planet, .{ 1000, 0, 1000 }).?;
    try testing.expectApproxEqAbs(@as(f32, 670), r.x0, 1e-3);
    const hole: types.ObjectType = .{ .odf = "h", .kind = .black_hole, .radius = 50 };
    try testing.expect(blockFor(&hole, .{ 0, 0, 0 }) == null);
}
