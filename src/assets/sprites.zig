//! Resolved sprites and sprite nodes from all `Sprites/*.spr` files.
//!
//! A sprite is a rectangle in a texture. Its coordinates are in units of the
//! current `@reference` size (`@referenceWidth`/`@referenceHeight`), so
//! `asteroid1 mastrfill 0 0 32 32` under `@reference=128` is the top-left
//! quarter-by-quarter tile. `@tmaterial` sets the blending for the sprites
//! that follow. A sprite node (`@sprite_node name sprite anim (w,h) (r,g,b)`)
//! gives a sprite a world size and colour; SOD sprite nodes and effects refer
//! to sprite nodes by name.

const std = @import("std");
const files = @import("../files.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const spr = @import("../formats/spr.zig");
const textures = @import("textures.zig");

pub const Blend = enum { additive, alpha_test, alpha };

pub const Sprite = struct {
    texture: []const u8,
    /// Rectangle in reference units; divide by `reference` to get UVs.
    rect: [4]f32,
    /// 0 = use the texture's real size.
    reference: [2]f32,
    blend: Blend,
    /// Flipbook animation (`@anim=`), "" for none.
    anim: []const u8 = "",
    /// Hotspot in pixels (`@origin=(x,y)`; cursors).
    origin: [2]f32 = .{ 0, 0 },
    /// Black is transparent (`@skip=(0,0,0)` before the sprite).
    key_black: bool = false,

    /// UV rectangle (u0, v0, u1, v1) for a texture of the given size.
    pub fn uv(self: Sprite, tex_w: f32, tex_h: f32) [4]f32 {
        const rw = if (self.reference[0] > 0) self.reference[0] else tex_w;
        const rh = if (self.reference[1] > 0) self.reference[1] else tex_h;
        return .{ self.rect[0] / rw, self.rect[1] / rh, (self.rect[0] + self.rect[2]) / rw, (self.rect[1] + self.rect[3]) / rh };
    }
};

pub const Node = struct {
    sprite: []const u8,
    /// Animation name ("const" = none).
    animation: []const u8,
    /// As written: for a billboard, half the width and height (see
    /// `extent`); otherwise the full width and height.
    size: [2]f32,
    colour: [3]f32,
    /// Always faces the camera (`billboard` after the colour).
    billboard: bool = false,

    /// Full width and height in world units. Storm3D draws a billboard
    /// from position - size to position + size (ST3D_Sprite::DrawScaled3D
    /// 0x63aa90; SetSize halves only non-billboard sizes), so billboards
    /// are twice their written size.
    pub fn extent(self: Node) [2]f32 {
        return if (self.billboard) .{ self.size[0] * 2, self.size[1] * 2 } else self.size;
    }
};

/// Particle emitter definition (`@emitter name ... @end_emitter`).
pub const Emitter = struct {
    pub const Kind = enum { spray, cloud, other };
    kind: Kind = .spray,
    /// Particle sprite; empty = plain dot ("particle").
    sprite: []const u8 = "",
    colour: [3]f32 = .{ 1, 1, 1 },
    /// Size growth per second (world units).
    expansion_rate: f32 = 0,
    /// Seconds between particles (spray).
    firing_period: f32 = 0.2,
    lifespan: f32 = 1,
    velocity: f32 = 0,
    /// Cone half-angle in degrees (spray).
    spread_angle: f32 = 0,
    particle_count: u32 = 10,
    cloud_radius: f32 = 0,
};

/// Keyframed sprite animation. Only the fields that change a sprite's look
/// as a whole are evaluated: `colour` (RGB tint) and `draw` (on/off).
/// Texture-flipbook fields (`offset`, `width`, ...) are kept as `other`.
pub const Animation = struct {
    pub const Field = enum { colour, draw, offset, other };
    /// How `offset` animations generate frames: `column` steps down the
    /// texture in key_count frames, `row` across it, `square` through a
    /// sqrt(n) x sqrt(n) grid (row by row).
    pub const Auto = enum { none, column, row, square };
    field: Field,
    length: f32,
    step: bool,
    keys: []const Key,
    key_count: u32 = 0,
    auto: Auto = .none,

    pub const Key = struct { time: f32, value: [3]f32 };

    pub const State = struct {
        visible: bool = true,
        tint: [3]f32 = .{ 1, 1, 1 },
    };

    /// Looping evaluation at time `t` seconds.
    pub fn evaluate(self: *const Animation, t: f32) State {
        if (self.keys.len == 0 or self.length <= 0 or self.field == .other or self.field == .offset) return .{};
        const time = @mod(t, self.length);
        // Last key at or before `time` (keys are sorted by time).
        var i: usize = 0;
        while (i + 1 < self.keys.len and self.keys[i + 1].time <= time) i += 1;
        var v = self.keys[i].value;
        if (!self.step and time >= self.keys[i].time) {
            // Interpolate towards the next key, wrapping to the first.
            const next = if (i + 1 < self.keys.len) self.keys[i + 1] else Key{ .time = self.length + self.keys[0].time, .value = self.keys[0].value };
            const span = next.time - self.keys[i].time;
            if (span > 0) {
                const f = std.math.clamp((time - self.keys[i].time) / span, 0, 1);
                for (&v, next.value) |*x, y| x.* += (y - x.*) * f;
            }
        }
        return switch (self.field) {
            .draw => .{ .visible = v[0] >= 0.5 },
            .colour => .{ .tint = v },
            .offset, .other => .{},
        };
    }

    /// Texture-coordinate offset (normalised) of an automatic flipbook at
    /// time `t`, looping; (0, 0) for anything else.
    pub fn uvOffset(self: *const Animation, t: f32) [2]f32 {
        if (self.field != .offset or self.auto == .none or self.key_count == 0 or self.length <= 0) return .{ 0, 0 };
        const n: f32 = @floatFromInt(self.key_count);
        const frame = @min(@floor(@mod(t, self.length) / self.length * n), n - 1);
        return switch (self.auto) {
            .column => .{ 0, frame / n },
            .row => .{ frame / n, 0 },
            .square => blk: {
                const g = @max(@round(@sqrt(n)), 1);
                break :blk .{ @mod(frame, g) / g, @floor(frame / g) / g };
            },
            .none => .{ 0, 0 },
        };
    }
};

pub const Library = struct {
    arena_state: std.heap.ArenaAllocator,
    /// Lowercased names.
    sprites: std.StringHashMapUnmanaged(Sprite) = .empty,
    nodes: std.StringHashMapUnmanaged(Node) = .empty,
    animations: std.StringHashMapUnmanaged(Animation) = .empty,
    emitters: std.StringHashMapUnmanaged(Emitter) = .empty,

    pub fn init(gpa: Allocator) Library {
        return .{ .arena_state = .init(gpa) };
    }

    pub fn deinit(self: *Library) void {
        self.arena_state.deinit();
    }

    /// Loads every `.spr` in the install's `Sprites` folder.
    pub fn loadInstall(self: *Library, io: Io, install_dir: Io.Dir) !void {
        var dir = try files.openDir(io, install_dir, "Sprites");
        defer dir.close(io);
        const a = self.arena_state.allocator();
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (e.kind != .file or !std.ascii.endsWithIgnoreCase(e.name, ".spr")) continue;
            const src = try dir.readFileAlloc(io, e.name, a, .limited(16 * 1024 * 1024));
            try self.add(try spr.parse(a, src));
        }
    }

    /// Adds one parsed table. Earlier definitions win (files are loaded in
    /// directory order; duplicates across files are rare).
    pub fn add(self: *Library, table: spr.SpriteTable) !void {
        const a = self.arena_state.allocator();
        var reference: [2]f32 = .{ 0, 0 };
        var blend: Blend = .alpha;
        var key_black = false;
        for (table.statements) |st| switch (st) {
            .setting => |s| {
                const v = std.fmt.parseFloat(f32, s.value) catch 0;
                if (std.ascii.eqlIgnoreCase(s.key, "reference")) {
                    reference = .{ v, v };
                } else if (std.ascii.eqlIgnoreCase(s.key, "referenceWidth")) {
                    reference[0] = v;
                } else if (std.ascii.eqlIgnoreCase(s.key, "referenceHeight")) {
                    reference[1] = v;
                } else if (std.ascii.eqlIgnoreCase(s.key, "tmaterial")) {
                    blend = blendFor(s.value);
                } else if (std.ascii.eqlIgnoreCase(s.key, "skip")) {
                    key_black = s.value.len > 0 and s.value[0] == '(';
                }
            },
            .sprite => |s| {
                const key = try std.ascii.allocLowerString(a, s.name);
                const gop = try self.sprites.getOrPut(a, key);
                if (!gop.found_existing) {
                    var sp: Sprite = .{
                        .texture = s.texture,
                        .rect = .{ s.u, s.v, s.width, s.height },
                        .reference = reference,
                        .blend = blend,
                        .key_black = key_black,
                    };
                    for (s.options) |o| {
                        if (std.ascii.eqlIgnoreCase(o.key, "anim")) {
                            sp.anim = o.value;
                        } else if (std.ascii.eqlIgnoreCase(o.key, "origin")) {
                            var it = std.mem.tokenizeAny(u8, o.value, "(), ");
                            for (&sp.origin) |*v| v.* = std.fmt.parseFloat(f32, it.next() orelse break) catch 0;
                        }
                    }
                    gop.value_ptr.* = sp;
                }
            },
            .node => |n| {
                const key = try std.ascii.allocLowerString(a, n.name);
                const gop = try self.nodes.getOrPut(a, key);
                if (!gop.found_existing) gop.value_ptr.* = .{ .sprite = n.sprite, .animation = n.animation, .size = n.size, .colour = n.colour, .billboard = n.billboard };
            },
            .emitter => |em| {
                const key = try std.ascii.allocLowerString(a, em.name);
                const gop = try self.emitters.getOrPut(a, key);
                if (gop.found_existing) continue;
                var e: Emitter = .{};
                for (em.properties) |prop| {
                    const k = prop.key;
                    const f = std.fmt.parseFloat(f32, prop.value) catch 0;
                    if (std.ascii.eqlIgnoreCase(k, "type")) {
                        e.kind = if (std.ascii.eqlIgnoreCase(prop.value, "spray")) .spray else if (std.ascii.eqlIgnoreCase(prop.value, "cloud")) .cloud else .other;
                    } else if (std.ascii.eqlIgnoreCase(k, "sprite")) {
                        e.sprite = prop.value;
                    } else if (std.ascii.eqlIgnoreCase(k, "pixel")) {
                        var it = std.mem.tokenizeAny(u8, prop.value, "(), ");
                        for (&e.colour) |*c| c.* = std.fmt.parseFloat(f32, it.next() orelse break) catch 1;
                    } else if (std.ascii.eqlIgnoreCase(k, "expansion_rate")) {
                        e.expansion_rate = f;
                    } else if (std.ascii.eqlIgnoreCase(k, "firing_period")) {
                        e.firing_period = f;
                    } else if (std.ascii.eqlIgnoreCase(k, "lifespan")) {
                        e.lifespan = f;
                    } else if (std.ascii.eqlIgnoreCase(k, "velocity")) {
                        e.velocity = f;
                    } else if (std.ascii.eqlIgnoreCase(k, "spread_angle")) {
                        e.spread_angle = f;
                    } else if (std.ascii.eqlIgnoreCase(k, "particle_count")) {
                        e.particle_count = @intFromFloat(@max(f, 0));
                    } else if (std.ascii.eqlIgnoreCase(k, "cloud_radius")) {
                        e.cloud_radius = f;
                    }
                }
                gop.value_ptr.* = e;
            },
            .animation => |an| {
                const key = try std.ascii.allocLowerString(a, an.name);
                const gop = try self.animations.getOrPut(a, key);
                if (gop.found_existing) continue;
                const field: Animation.Field = if (std.ascii.eqlIgnoreCase(an.field, "colour") or std.ascii.eqlIgnoreCase(an.field, "color"))
                    .colour
                else if (std.ascii.eqlIgnoreCase(an.field, "draw"))
                    .draw
                else if (std.ascii.eqlIgnoreCase(an.field, "offset"))
                    .offset
                else
                    .other;
                var auto: Animation.Auto = .none;
                for (an.options) |o| {
                    if (!std.ascii.eqlIgnoreCase(o.key, "auto")) continue;
                    auto = if (std.ascii.eqlIgnoreCase(o.value, "column")) .column else if (std.ascii.eqlIgnoreCase(o.value, "row")) .row else if (std.ascii.eqlIgnoreCase(o.value, "square")) .square else .none;
                }
                const keys = try a.alloc(Animation.Key, an.keyframes.len);
                for (keys, an.keyframes) |*k, kf| {
                    k.* = .{ .time = if (kf.len > 0) kf[0] else 0, .value = .{ 1, 1, 1 } };
                    for (kf[1..@min(kf.len, 4)], 0..) |x, j| k.value[j] = x;
                }
                gop.value_ptr.* = .{
                    .field = field,
                    .length = an.length,
                    .step = std.ascii.eqlIgnoreCase(an.interpolation, "step"),
                    .keys = keys,
                    .key_count = an.key_count,
                    .auto = auto,
                };
            },
            else => {},
        };
    }

    pub fn sprite(self: *const Library, name: []const u8) ?Sprite {
        var buf: [128]u8 = undefined;
        if (name.len > buf.len) return null;
        return self.sprites.get(std.ascii.lowerString(buf[0..name.len], name));
    }

    pub fn emitter(self: *const Library, name: []const u8) ?Emitter {
        var buf: [128]u8 = undefined;
        if (name.len > buf.len) return null;
        return self.emitters.get(std.ascii.lowerString(buf[0..name.len], name));
    }

    /// Animation by name; null for "const" and unknown names.
    pub fn animation(self: *const Library, name: []const u8) ?*const Animation {
        var buf: [128]u8 = undefined;
        if (name.len > buf.len) return null;
        return self.animations.getPtr(std.ascii.lowerString(buf[0..name.len], name));
    }

    /// Sprite node by name. Models number repeated lights ("redstrobe_15",
    /// "whitestrobe_1_2", "metrion3_c"); without an exact match, '_'
    /// suffixes are dropped one at a time.
    pub fn node(self: *const Library, name: []const u8) ?Node {
        var buf: [128]u8 = undefined;
        if (name.len > buf.len) return null;
        const lower = std.ascii.lowerString(buf[0..name.len], name);
        var key = lower;
        while (true) {
            if (self.nodes.get(key)) |n| return n;
            const us = std.mem.lastIndexOfScalar(u8, key, '_') orelse return null;
            key = key[0..us];
        }
    }
};

pub fn blendFor(material: []const u8) Blend {
    if (std.ascii.startsWithIgnoreCase(material, "add")) return .additive;
    if (std.ascii.eqlIgnoreCase(material, "alphathreshold")) return .alpha_test;
    return .alpha;
}

test "cursor sprites: animation, hotspot and colour key" {
    var lib = Library.init(std.testing.allocator);
    defer lib.deinit();
    const src = "sprite_table\n@skip=(0,0,0)\n@referenceWidth=128\n@referenceHeight=64\n" ++
        "c_move curs_move 0 0 32 32 @anim=cursor4x1 @cursor @origin=(16,16)\n@skip=off\nplain t 0 0 8 8\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try lib.add(try spr.parse(arena.allocator(), src));
    const c = lib.sprite("C_MOVE").?;
    try std.testing.expectEqualStrings("cursor4x1", c.anim);
    try std.testing.expectEqual([2]f32{ 16, 16 }, c.origin);
    try std.testing.expect(c.key_black);
    try std.testing.expectEqual([2]f32{ 128, 64 }, c.reference);
    try std.testing.expect(!lib.sprite("plain").?.key_black);
}

test "emitters" {
    var lib = Library.init(std.testing.allocator);
    defer lib.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try lib.add(try spr.parse(arena.allocator(), "sprite_table\n@emitter steamsml\ntype=spray\npixel=(0.1,0.3,0.9)\nsprite=ventgas\nlifespan=1.999\nvelocity=8.0\nspread_angle=5.0\n@end_emitter\n"));
    const e = lib.emitter("SteamSml").?;
    try std.testing.expectEqual(Emitter.Kind.spray, e.kind);
    try std.testing.expectEqualStrings("ventgas", e.sprite);
    try std.testing.expectEqual([3]f32{ 0.1, 0.3, 0.9 }, e.colour);
    try std.testing.expectEqual(@as(f32, 8), e.velocity);
}

test "animations: step draw and looping linear colour" {
    var lib = Library.init(std.testing.allocator);
    defer lib.deinit();
    const src =
        "sprite_table\n@animation strobe\ndraw 4 2.0 step\n@keyframes\n0.0 1\n0.1 0\n0.2 1\n0.3 0\n" ++
        "@animation blue1.colour\ncolour 2 4.0 linear\n@keyframes\n0.0 (0,0,0)\n2.0 (1,1,1)\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try lib.add(try spr.parse(arena.allocator(), src));
    const strobe = lib.animation("STROBE").?;
    try std.testing.expect(strobe.evaluate(0.05).visible);
    try std.testing.expect(!strobe.evaluate(0.15).visible);
    try std.testing.expect(!strobe.evaluate(1.5).visible);
    try std.testing.expect(strobe.evaluate(2.05).visible); // loops
    const blue = lib.animation("blue1.colour").?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), blue.evaluate(1.0).tint[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), blue.evaluate(3.0).tint[0], 1e-5); // back towards key 0
    try std.testing.expect(lib.animation("const") == null);
}

test "flipbook offsets" {
    var lib = Library.init(std.testing.allocator);
    defer lib.deinit();
    const src =
        "sprite_table\n@animation tex1x4\noffset 4 0.5 step\n@auto=column\n@keyframes\n" ++
        "@animation tex4x4\noffset 16 1.6 step\n@auto=square\n@keyframes\n" ++
        "@animation tex3x1\noffset 3 3.0 step\n@auto=row\n@keyframes\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try lib.add(try spr.parse(arena.allocator(), src));
    try std.testing.expectEqual([2]f32{ 0, 0.5 }, lib.animation("tex1x4").?.uvOffset(0.26));
    try std.testing.expectEqual([2]f32{ 0.25, 0.25 }, lib.animation("tex4x4").?.uvOffset(0.55)); // frame 5
    try std.testing.expectEqual([2]f32{ 1.0 / 3.0, 0 }, lib.animation("tex3x1").?.uvOffset(1.5));
    try std.testing.expectEqual([2]f32{ 0, 0 }, lib.animation("tex1x4").?.uvOffset(0.5)); // loops
}

test "settings apply to following sprites; nodes" {
    var lib = Library.init(std.testing.allocator);
    defer lib.deinit();
    const src =
        "sprite_table\n@reference=128\n@tmaterial=alphathreshold\n" ++
        "asteroid2\tmastrfill\t0\t32\t32\t32\n" ++
        "@referenceWidth=256\n@tmaterial=additive\nBallflare xlite1 32 0 32 32\n" ++
        "@sprite_node redstrobe Ballflare strobe (.5,.5) (1,0,0) billboard\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try lib.add(try spr.parse(arena.allocator(), src));

    const a = lib.sprite("ASTEROID2").?;
    try std.testing.expectEqual(Blend.alpha_test, a.blend);
    try std.testing.expectEqual([4]f32{ 0, 0.25, 0.25, 0.5 }, a.uv(128, 128));
    const b = lib.sprite("ballflare").?;
    try std.testing.expectEqual(Blend.additive, b.blend);
    try std.testing.expectEqual([4]f32{ 0.125, 0, 0.25, 0.25 }, b.uv(64, 64));
    const n = lib.node("RedStrobe").?;
    // Billboards span position ± size.
    try std.testing.expect(n.billboard);
    try std.testing.expectEqual([2]f32{ 1, 1 }, n.extent());
    try std.testing.expectEqualStrings("Ballflare", n.sprite);
    try std.testing.expectEqual([2]f32{ 0.5, 0.5 }, n.size);
    try std.testing.expect(lib.node("redstrobe_15") != null);
    try std.testing.expect(lib.node("redstrobe_1_2") != null);
}
