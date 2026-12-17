//! Finds and decodes the textures SOD models refer to.
//!
//! Models name textures without folder or extension ("fdestroy",
//! "RUpgrade"); the game keeps them all in `Textures/RGB` as TGA files.
//! Lookups are case-insensitive.

const std = @import("std");
const files = @import("../files.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const image = @import("../formats/image.zig");
const tga = @import("../formats/tga.zig");
const bmp = @import("../formats/bmp.zig");

pub const Image = image.Image;

pub const TextureIndex = struct {
    arena_state: std.heap.ArenaAllocator,
    dir: Io.Dir,
    /// Lowercased name without extension -> file name in `dir`.
    files: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// Indexes `Textures/RGB` under the install root.
    pub fn open(gpa: Allocator, io: Io, install_dir: Io.Dir) !TextureIndex {
        var textures = try files.openDir(io, install_dir, "Textures");
        defer textures.close(io);
        const rgb = try files.openDir(io, textures, "RGB");
        var self: TextureIndex = .{ .arena_state = .init(gpa), .dir = rgb };
        errdefer self.deinit(io);
        const arena = self.arena_state.allocator();

        var it = rgb.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const dot = std.mem.lastIndexOfScalar(u8, entry.name, '.') orelse continue;
            const ext = entry.name[dot + 1 ..];
            if (!std.ascii.eqlIgnoreCase(ext, "tga") and !std.ascii.eqlIgnoreCase(ext, "bmp")) continue;
            const key = try std.ascii.allocLowerString(arena, entry.name[0..dot]);
            // Prefer TGA when both exist.
            const gop = try self.files.getOrPut(arena, key);
            if (!gop.found_existing or std.ascii.eqlIgnoreCase(ext, "tga")) {
                gop.value_ptr.* = try arena.dupe(u8, entry.name);
            }
        }
        return self;
    }

    pub fn deinit(self: *TextureIndex, io: Io) void {
        self.dir.close(io);
        self.arena_state.deinit();
        self.* = undefined;
    }

    pub fn contains(self: *const TextureIndex, name: []const u8) bool {
        return self.fileName(name) != null;
    }

    /// File for a texture name. Planets name "PB_CLSSD" but ship numbered
    /// variants ("PB_CLSSD1", "PB_CLSSD2"); without an exact match the
    /// first variant is used.
    pub fn fileName(self: *const TextureIndex, name: []const u8) ?[]const u8 {
        var buf: [257]u8 = undefined;
        if (name.len + 1 > buf.len) return null;
        const lower = std.ascii.lowerString(buf[0..name.len], name);
        if (self.files.get(lower)) |f| return f;
        buf[name.len] = '1';
        return self.files.get(buf[0 .. name.len + 1]);
    }

    /// Decodes a texture by model name. Caller owns the pixels.
    pub fn load(self: *const TextureIndex, gpa: Allocator, io: Io, name: []const u8) !Image {
        const file = self.fileName(name) orelse return error.TextureNotFound;
        const bytes = try self.dir.readFileAlloc(io, file, gpa, .limited(64 * 1024 * 1024));
        defer gpa.free(bytes);
        if (std.ascii.endsWithIgnoreCase(file, ".bmp")) return bmp.decode(gpa, bytes);
        return tga.decode(gpa, bytes);
    }
};

/// A full mip chain (level 0 first, tightly packed RGBA8), built with a 2x2
/// box filter. Non-power-of-two sizes round down per level.
pub fn buildMipChain(gpa: Allocator, img: Image) !struct { data: []u8, levels: u32 } {
    var levels: u32 = 1;
    var total: usize = @as(usize, img.width) * img.height * 4;
    var w = img.width;
    var h = img.height;
    while (w > 1 or h > 1) {
        w = @max(1, w / 2);
        h = @max(1, h / 2);
        total += @as(usize, w) * h * 4;
        levels += 1;
    }
    const data = try gpa.alloc(u8, total);
    @memcpy(data[0..img.pixels.len], img.pixels);

    var src_off: usize = 0;
    var dst_off: usize = img.pixels.len;
    var sw: usize = img.width;
    var sh: usize = img.height;
    for (1..levels) |_| {
        const dw = @max(1, sw / 2);
        const dh = @max(1, sh / 2);
        for (0..dh) |y| {
            for (0..dw) |x| {
                for (0..4) |c| {
                    var sum: u32 = 0;
                    for ([_]usize{ 0, 1 }) |dy| {
                        for ([_]usize{ 0, 1 }) |dx| {
                            const sx = @min(x * 2 + dx, sw - 1);
                            const sy = @min(y * 2 + dy, sh - 1);
                            sum += data[src_off + (sy * sw + sx) * 4 + c];
                        }
                    }
                    data[dst_off + (y * dw + x) * 4 + c] = @intCast((sum + 2) / 4);
                }
            }
        }
        src_off = dst_off;
        dst_off += dw * dh * 4;
        sw = dw;
        sh = dh;
    }
    return .{ .data = data, .levels = levels };
}

test "mip chain" {
    const gpa = std.testing.allocator;
    var px = [_]u8{
        0,   0,   0,   255, 255, 255, 255, 255, 0, 0, 0, 255, 0, 0, 0, 255,
        255, 255, 255, 255, 255, 255, 255, 255, 0, 0, 0, 255, 0, 0, 0, 255,
    };
    const img: Image = .{ .width = 4, .height = 2, .pixels = &px, .has_alpha = false };
    const mips = try buildMipChain(gpa, img);
    defer gpa.free(mips.data);
    try std.testing.expectEqual(@as(u32, 3), mips.levels); // 4x2, 2x1, 1x1
    try std.testing.expectEqual(@as(usize, (8 + 2 + 1) * 4), mips.data.len);
    try std.testing.expectEqual(@as(u8, 191), mips.data[32]); // avg(0,255,255,255)
    try std.testing.expectEqual(@as(u8, 0), mips.data[36]);
    try std.testing.expectEqual(@as(u8, 96), mips.data[40]); // avg(191, 0, 191, 0), rows clamped
}
