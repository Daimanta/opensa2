//! Object sizes for the simulation: the bounding radius of an object's
//! model (most detailed LOD, times `scaleSOD`). Read from the SOD files and
//! cached by model name. Optional: without it every radius is 0.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sod = @import("../formats/sod.zig");
const model = @import("../assets/model.zig");
const textures = @import("../assets/textures.zig");

pub const Sizes = struct {
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    /// Lowercased file stem -> path relative to `dir`.
    files: std.StringHashMapUnmanaged([]const u8) = .empty,
    cache: std.StringHashMapUnmanaged(Size) = .empty,
    arena: std.heap.ArenaAllocator,

    /// Indexes every .sod under `sod_dir` (case-insensitive names).
    pub fn init(gpa: Allocator, io: Io, sod_dir: Io.Dir) !Sizes {
        var self: Sizes = .{ .gpa = gpa, .io = io, .dir = sod_dir, .arena = .init(gpa) };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        var walker = try sod_dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.ascii.endsWithIgnoreCase(entry.basename, ".sod")) continue;
            const stem = entry.basename[0 .. entry.basename.len - 4];
            try self.files.put(a, try std.ascii.allocLowerString(a, stem), try a.dupe(u8, entry.path));
        }
        return self;
    }

    pub fn deinit(self: *Sizes) void {
        self.arena.deinit();
    }

    /// A model's bounding radius and its box (model space), all 0 when
    /// unknown.
    pub const Size = struct {
        radius: f32 = 0,
        min: [3]f32 = .{ 0, 0, 0 },
        max: [3]f32 = .{ 0, 0, 0 },
    };

    /// Bounding radius of model `name` (no extension), or 0.
    pub fn radius(self: *Sizes, name: []const u8) f32 {
        return self.size(name).radius;
    }

    /// Radius and box of model `name` (no extension).
    pub fn size(self: *Sizes, name: []const u8) Size {
        var buf: [128]u8 = undefined;
        if (name.len > buf.len) return .{};
        const lower = std.ascii.lowerString(&buf, name);
        if (self.cache.get(lower)) |r| return r;
        const a = self.arena.allocator();
        const key = a.dupe(u8, lower) catch return .{};
        const r = self.compute(key) catch Size{};
        self.cache.put(a, key, r) catch {};
        return r;
    }

    fn compute(self: *Sizes, key: []const u8) !Size {
        const path = self.files.get(key) orelse return .{};
        var tmp = std.heap.ArenaAllocator.init(self.gpa);
        defer tmp.deinit();
        const t = tmp.allocator();
        const bytes = try self.dir.readFileAlloc(self.io, path, t, .limited(256 * 1024 * 1024));
        var file = try sod.parse(t, bytes);
        const m = try model.build(t, &file, .{ .lod = model.mostDetailedLod(&file) });
        var r2: f32 = 0;
        var out: Size = .{ .min = @splat(std.math.inf(f32)), .max = @splat(-std.math.inf(f32)) };
        for (m.vertices) |v| {
            r2 = @max(r2, v.position[0] * v.position[0] + v.position[1] * v.position[1] + v.position[2] * v.position[2]);
            for (0..3) |k| {
                out.min[k] = @min(out.min[k], v.position[k]);
                out.max[k] = @max(out.max[k], v.position[k]);
            }
        }
        if (m.vertices.len == 0) return .{};
        out.radius = @sqrt(r2);
        return out;
    }
};
