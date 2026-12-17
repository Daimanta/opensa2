//! SOD: Storm3D scene/mesh files (ships, stations, effects, backgrounds).
//!
//! Two header families and eleven versions ship with the game:
//!
//!   `StarTrekDB` 1.0 1.2 1.4 1.5   older, mostly effect and special-weapon
//!   `Storm3D_SW` 1.6 1.7 1.8 1.9 1.91 1.92 1.93
//!
//! Layout (all little-endian; "ident" = u16 length + that many bytes):
//!
//!   magic[10] f32 version
//!   [texture materials]   StarTrekDB, or Storm3D <= 1.6:
//!                           u16 n, n x { ident name, ident texture,
//!                                        f32 unknown, u8 mode[3] }
//!   lighting materials      u16 n, n x { ident name, f32 ambient[3],
//!                           diffuse[3], specular[3], f32 power,
//!                           u8 model, (>= 1.9) u8 flag }
//!   nodes                   u16 n, n x { u16 type, ident name,
//!                           ident parent, f32 transform[12], payload }
//!       type 0 null / hardpoint, 3 sprite: no payload
//!       type 12 emitter: ident emitter name
//!       type 1 mesh: see `readMesh`
//!   [animation channels]  version > 1.2: u16 n, n x { ident node,
//!                           u16 keys, f32 period, u16 kind, keys... }
//!                           kind 0: 3x4 transform per key; kind 5: f32
//!   [animation references] Storm3D: u16 n, n x { u8 kind, ident node,
//!                           ident animation, (>= 1.8) f32 time offset }
//!
//! Version 1.0 (only Wviracod.SOD, which the game never references) has a
//! different node layout and is rejected with `error.UnsupportedVersion`.
//! See docs/formats/sod.md for the field-by-field notes.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Magic = enum { storm3d_sw, star_trek_db };

/// Format version in hundredths: 1.93 -> 193.
pub const Version = struct {
    magic: Magic,
    hundredths: u16,

    pub fn storm3d(v: Version) bool {
        return v.magic == .storm3d_sw;
    }

    pub fn atLeast(v: Version, hundredths: u16) bool {
        return v.hundredths >= hundredths;
    }
};

pub const TextureMaterial = struct {
    name: []const u8,
    texture: []const u8,
    /// Usually 0; sometimes 0.5, 1.0 or small fractions. Meaning unknown.
    unknown: f32,
    /// Usually 2,1,2. Probably filtering/wrap/blend modes.
    modes: [3]u8,
};

pub const LightingMaterial = struct {
    name: []const u8,
    ambient: [3]f32,
    diffuse: [3]f32,
    specular: [3]f32,
    specular_power: f32,
    /// 0 constant, 1 lambert, 2 phong, 3 (rare). Storm3D lighting models.
    lighting_model: u8,
    /// Version >= 1.9 only; 0 or 1 (0 on team-colour materials).
    flag: ?u8,
};

pub const NodeType = enum(u16) {
    null = 0,
    mesh = 1,
    sprite = 3,
    emitter = 12,
    _,
};

pub const Corner = struct {
    vertex: u16,
    texcoord: u16,
};

pub const FaceGroup = struct {
    lighting_material: []const u8,
    triangles: []const [3]Corner,
};

pub const Texture = struct {
    name: []const u8,
    /// Version >= 1.93. 0x200 marks a bump map.
    flags: u32 = 0,

    pub const bump_map: u32 = 0x200;
};

pub const Mesh = struct {
    /// Render material for Storm3D >= 1.7 (`opaque`, `default`,
    /// `additive`, `wormhole`, `alphathreshold`); for older files the name
    /// of an entry in `Sod.texture_materials`.
    material: []const u8,
    /// Zero to two textures (base, optional bump map). Empty for older
    /// files, where the texture comes from the texture material.
    textures: []const Texture,
    /// Version >= 1.93 mesh flags: 4 normally, 6 with a bump map, 0 rare.
    flags: u32 = 0,
    /// Version >= 1.91: usually empty; for a few ships the base texture
    /// name plus "b" (e.g. "kassaultb"), apparently an alternate skin.
    alternate_texture: []const u8 = "",
    vertices: []const [3]f32,
    texcoords: []const [2]f32,
    groups: []const FaceGroup,
    /// Armada culls back faces in software only when this is set.
    cull_backfaces: bool,
    /// Trailing vertex indices after the cull byte; almost always empty.
    extra_indices: []const u16 = &.{},
};

pub const Node = struct {
    type: NodeType,
    name: []const u8,
    /// Empty for root nodes.
    parent: []const u8,
    /// Row-major 3x4: rotation/scale rows, then translation.
    transform: [12]f32,
    payload: Payload,

    pub const Payload = union(enum) {
        none,
        mesh: Mesh,
        /// Name of the emitter definition (in the sprites folder).
        emitter: []const u8,
    };
};

pub const Channel = struct {
    node: []const u8,
    period: f32,
    keys: Keys,

    pub const Keys = union(enum) {
        transform: []const [12]f32,
        scalar: []const f32,
    };
};

pub const AnimationRef = struct {
    kind: u8,
    node: []const u8,
    animation: []const u8,
    time_offset: f32,
};

pub const Sod = struct {
    version: Version,
    texture_materials: []const TextureMaterial,
    lighting_materials: []const LightingMaterial,
    nodes: []const Node,
    channels: []const Channel,
    animation_refs: []const AnimationRef,
    /// Problems the game would tolerate.
    warnings: Warnings,

    pub fn findNode(self: *const Sod, name: []const u8) ?*const Node {
        for (self.nodes) |*n| {
            if (std.ascii.eqlIgnoreCase(n.name, name)) return n;
        }
        return null;
    }

    pub fn parentOf(self: *const Sod, node: *const Node) ?*const Node {
        if (node.parent.len == 0) return null;
        return self.findNode(node.parent);
    }

    /// Node transform composed with all its ancestors (model space).
    pub fn worldTransform(self: *const Sod, node: *const Node) Transform {
        var m = node.transform;
        var current = node;
        var depth: usize = 0;
        while (self.parentOf(current)) |parent| : (depth += 1) {
            if (depth == 64) break; // cyclic hierarchy guard
            m = composeTransforms(m, parent.transform);
            current = parent;
        }
        return m;
    }
};

/// Row-major 3x4 transform as stored in SOD files: rows 0..2 are the
/// rotation/scale basis, row 3 the translation. Row-vector convention:
/// p' = p * R + T.
pub const Transform = [12]f32;

pub const identity_transform: Transform = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0 };

pub fn transformPoint(m: Transform, p: [3]f32) [3]f32 {
    return .{
        p[0] * m[0] + p[1] * m[3] + p[2] * m[6] + m[9],
        p[0] * m[1] + p[1] * m[4] + p[2] * m[7] + m[10],
        p[0] * m[2] + p[1] * m[5] + p[2] * m[8] + m[11],
    };
}

pub fn transformVector(m: Transform, v: [3]f32) [3]f32 {
    return .{
        v[0] * m[0] + v[1] * m[3] + v[2] * m[6],
        v[0] * m[1] + v[1] * m[4] + v[2] * m[7],
        v[0] * m[2] + v[1] * m[5] + v[2] * m[8],
    };
}

/// `a` then `b`: the result maps a point through `a`, then through `b`.
pub fn composeTransforms(a: Transform, b: Transform) Transform {
    var r: Transform = undefined;
    for (0..3) |row| {
        for (0..3) |col| {
            r[row * 3 + col] = a[row * 3] * b[col] + a[row * 3 + 1] * b[3 + col] + a[row * 3 + 2] * b[6 + col];
        }
    }
    const t = transformPoint(b, .{ a[9], a[10], a[11] });
    r[9] = t[0];
    r[10] = t[1];
    r[11] = t[2];
    return r;
}

pub const Warnings = struct {
    /// Bytes after the last section.
    trailing_bytes: usize = 0,
    /// Face corners pointing past the vertex or texcoord arrays.
    bad_indices: u32 = 0,
    /// Polygons with fewer than three corners (version 1.2).
    degenerate_polygons: u32 = 0,

    pub fn any(w: Warnings) bool {
        return w.trailing_bytes != 0 or w.bad_indices != 0 or w.degenerate_polygons != 0;
    }
};

pub const Error = error{
    NotASod,
    UnsupportedVersion,
    Truncated,
    UnknownNodeType,
    UnknownChannelKind,
} || Allocator.Error;

pub fn readVersion(bytes: []const u8) Error!Version {
    if (bytes.len < 14) return error.NotASod;
    const magic: Magic = if (std.mem.eql(u8, bytes[0..10], "Storm3D_SW"))
        .storm3d_sw
    else if (std.mem.eql(u8, bytes[0..10], "StarTrekDB"))
        .star_trek_db
    else
        return error.NotASod;
    const v: f32 = @bitCast(std.mem.readInt(u32, bytes[10..14], .little));
    if (!std.math.isFinite(v) or v < 0 or v > 100) return error.UnsupportedVersion;
    return .{ .magic = magic, .hundredths = @intFromFloat(@round(v * 100)) };
}

/// Parses a SOD file. Strings point into `bytes`; arrays come from `arena`.
pub fn parse(arena: Allocator, bytes: []const u8) Error!Sod {
    const version = try readVersion(bytes);
    if (!version.atLeast(120)) return error.UnsupportedVersion;

    var r: Reader = .{ .bytes = bytes, .pos = 14 };
    var warnings: Warnings = .{};

    var texture_materials: []TextureMaterial = &.{};
    if (!version.storm3d() or !version.atLeast(170)) {
        texture_materials = try arena.alloc(TextureMaterial, try r.count(4));
        for (texture_materials) |*tm| {
            tm.* = .{
                .name = try r.ident(),
                .texture = try r.ident(),
                .unknown = try r.f32_(),
                .modes = (try r.take(3))[0..3].*,
            };
        }
    }

    const lighting_materials = try arena.alloc(LightingMaterial, try r.count(42));
    for (lighting_materials) |*lm| {
        lm.* = .{
            .name = try r.ident(),
            .ambient = try r.vec(3),
            .diffuse = try r.vec(3),
            .specular = try r.vec(3),
            .specular_power = try r.f32_(),
            .lighting_model = try r.u8_(),
            .flag = if (version.storm3d() and version.atLeast(190)) try r.u8_() else null,
        };
    }

    const nodes = try arena.alloc(Node, try r.count(54));
    for (nodes) |*node| {
        const raw_type = try r.u16_();
        node.* = .{
            .type = @fromBackingInt(@intCast(raw_type)),
            .name = try r.ident(),
            .parent = try r.ident(),
            .transform = try r.vec(12),
            .payload = .none,
        };
        switch (node.type) {
            .null, .sprite => {},
            .emitter => node.payload = .{ .emitter = try r.ident() },
            .mesh => node.payload = .{ .mesh = try readMesh(arena, &r, version, &warnings) },
            _ => return error.UnknownNodeType,
        }
    }

    var channels: []Channel = &.{};
    if (version.atLeast(140)) {
        channels = try arena.alloc(Channel, try r.count(10));
        for (channels) |*ch| {
            const node = try r.ident();
            const key_count = try r.u16_();
            const period = try r.f32_();
            const kind = try r.u16_();
            ch.* = .{ .node = node, .period = period, .keys = switch (kind) {
                0 => blk: {
                    const keys = try arena.alloc([12]f32, try r.checkedCount(key_count, 48));
                    for (keys) |*k| k.* = try r.vec(12);
                    break :blk .{ .transform = keys };
                },
                5 => blk: {
                    const keys = try arena.alloc(f32, try r.checkedCount(key_count, 4));
                    for (keys) |*k| k.* = try r.f32_();
                    break :blk .{ .scalar = keys };
                },
                else => return error.UnknownChannelKind,
            } };
        }
    }

    var refs: []AnimationRef = &.{};
    if (version.storm3d()) {
        refs = try arena.alloc(AnimationRef, try r.count(5));
        for (refs) |*ref| {
            ref.* = .{
                .kind = try r.u8_(),
                .node = try r.ident(),
                .animation = try r.ident(),
                .time_offset = if (version.atLeast(180)) try r.f32_() else 0,
            };
        }
    }

    warnings.trailing_bytes = bytes.len - r.pos;
    return .{
        .version = version,
        .texture_materials = texture_materials,
        .lighting_materials = lighting_materials,
        .nodes = nodes,
        .channels = channels,
        .animation_refs = refs,
        .warnings = warnings,
    };
}

fn readMesh(arena: Allocator, r: *Reader, version: Version, warnings: *Warnings) Error!Mesh {
    if (!version.atLeast(140)) return readMeshV12(arena, r, warnings);

    var mesh: Mesh = .{
        .material = try r.ident(),
        .textures = &.{},
        .vertices = &.{},
        .texcoords = &.{},
        .groups = &.{},
        .cull_backfaces = false,
    };
    if (version.storm3d() and version.atLeast(193)) {
        mesh.flags = try r.u32_();
        const textures = try arena.alloc(Texture, try r.checkedCount(try r.u32_(), 6));
        for (textures) |*t| t.* = .{ .name = try r.ident(), .flags = try r.u32_() };
        mesh.textures = textures;
    } else if (version.storm3d() and version.atLeast(170)) {
        const textures = try arena.alloc(Texture, 1);
        textures[0] = .{ .name = try r.ident() };
        mesh.textures = textures;
    }
    if (version.storm3d() and version.atLeast(191)) mesh.alternate_texture = try r.ident();
    if (version.storm3d() and version.atLeast(192)) _ = try r.u16_(); // always 0

    const vertex_count = try r.u16_();
    const texcoord_count = try r.u16_();
    const group_count = try r.u16_();

    const vertices = try arena.alloc([3]f32, try r.checkedCount(vertex_count, 12));
    for (vertices) |*v| v.* = try r.vec(3);
    const texcoords = try arena.alloc([2]f32, try r.checkedCount(texcoord_count, 8));
    for (texcoords) |*t| t.* = try r.vec(2);

    const groups = try arena.alloc(FaceGroup, try r.checkedCount(group_count, 4));
    for (groups) |*g| {
        const face_count = try r.u16_();
        const material = try r.ident();
        const tris = try arena.alloc([3]Corner, try r.checkedCount(face_count, 12));
        for (tris) |*tri| {
            for (tri) |*c| {
                c.* = .{ .vertex = try r.u16_(), .texcoord = try r.u16_() };
                if (c.vertex >= vertex_count or c.texcoord >= texcoord_count) warnings.bad_indices += 1;
            }
        }
        g.* = .{ .lighting_material = material, .triangles = tris };
    }
    mesh.vertices = vertices;
    mesh.texcoords = texcoords;
    mesh.groups = groups;

    mesh.cull_backfaces = (try r.u8_()) == 1;
    const extra = try arena.alloc(u16, try r.checkedCount(try r.u16_(), 2));
    for (extra) |*e| e.* = try r.u16_();
    mesh.extra_indices = extra;
    return mesh;
}

/// StarTrekDB 1.2: one lighting material per mesh, polygons with their own
/// corner counts (triangulated here as fans), no cull byte.
fn readMeshV12(arena: Allocator, r: *Reader, warnings: *Warnings) Error!Mesh {
    const texture_material = try r.ident();
    const lighting_material = try r.ident();
    const vertex_count = try r.u16_();
    const polygon_count = try r.u16_();
    const texcoord_count = try r.u16_();

    const vertices = try arena.alloc([3]f32, try r.checkedCount(vertex_count, 12));
    for (vertices) |*v| v.* = try r.vec(3);
    const texcoords = try arena.alloc([2]f32, try r.checkedCount(texcoord_count, 8));
    for (texcoords) |*t| t.* = try r.vec(2);

    var tris: std.ArrayList([3]Corner) = .empty;
    var corners: std.ArrayList(Corner) = .empty;
    for (0..polygon_count) |_| {
        const n = try r.u16_();
        corners.clearRetainingCapacity();
        for (0..n) |_| {
            const c: Corner = .{ .vertex = try r.u16_(), .texcoord = try r.u16_() };
            if (c.vertex >= vertex_count or c.texcoord >= texcoord_count) warnings.bad_indices += 1;
            try corners.append(arena, c);
        }
        if (n < 3) {
            warnings.degenerate_polygons += 1;
            continue;
        }
        for (1..n - 1) |i| try tris.append(arena, .{ corners.items[0], corners.items[i], corners.items[i + 1] });
    }

    const groups = try arena.alloc(FaceGroup, 1);
    groups[0] = .{ .lighting_material = lighting_material, .triangles = tris.items };
    return .{
        .material = texture_material,
        .textures = &.{},
        .vertices = vertices,
        .texcoords = texcoords,
        .groups = groups,
        .cull_backfaces = false,
    };
}

const Reader = struct {
    bytes: []const u8,
    pos: usize,

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (r.bytes.len - r.pos < n) return error.Truncated;
        defer r.pos += n;
        return r.bytes[r.pos..][0..n];
    }

    fn u8_(r: *Reader) Error!u8 {
        return (try r.take(1))[0];
    }

    fn u16_(r: *Reader) Error!u16 {
        return std.mem.readInt(u16, (try r.take(2))[0..2], .little);
    }

    fn u32_(r: *Reader) Error!u32 {
        return std.mem.readInt(u32, (try r.take(4))[0..4], .little);
    }

    fn f32_(r: *Reader) Error!f32 {
        return @bitCast(try r.u32_());
    }

    fn vec(r: *Reader, comptime n: usize) Error![n]f32 {
        var out: [n]f32 = undefined;
        for (&out) |*v| v.* = try r.f32_();
        return out;
    }

    fn ident(r: *Reader) Error![]const u8 {
        return r.take(try r.u16_());
    }

    /// Reads a u16 element count and checks that at least `min_size` bytes
    /// per element remain, so garbage cannot trigger huge allocations.
    fn count(r: *Reader, min_size: usize) Error!usize {
        return r.checkedCount(try r.u16_(), min_size);
    }

    fn checkedCount(r: *Reader, n: usize, min_size: usize) Error!usize {
        if (n * min_size > r.bytes.len - r.pos) return error.Truncated;
        return n;
    }
};

// Tests build small files in memory with this writer.
const testing = std.testing;

const Builder = struct {
    buf: std.ArrayList(u8) = .empty,

    fn raw(b: *Builder, bytes: []const u8) !void {
        try b.buf.appendSlice(testing.allocator, bytes);
    }
    fn int(b: *Builder, comptime T: type, v: T) !void {
        var tmp: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &tmp, v, .little);
        try b.raw(&tmp);
    }
    fn float(b: *Builder, v: f32) !void {
        try b.int(u32, @bitCast(v));
    }
    fn floats(b: *Builder, vs: []const f32) !void {
        for (vs) |v| try b.float(v);
    }
    fn ident(b: *Builder, s: []const u8) !void {
        try b.int(u16, @intCast(s.len));
        try b.raw(s);
    }
    fn header(b: *Builder, magic: []const u8, version: f32) !void {
        try b.raw(magic);
        try b.float(version);
    }
    fn lightingMaterial(b: *Builder, name: []const u8, with_flag: bool) !void {
        try b.ident(name);
        try b.floats(&.{ 0.5, 0.5, 0.5, 1, 1, 1, 0, 0, 0, 50 });
        try b.int(u8, 2);
        if (with_flag) try b.int(u8, 1);
    }
    fn nodeHeader(b: *Builder, kind: u16, name: []const u8, parent: []const u8) !void {
        try b.int(u16, kind);
        try b.ident(name);
        try b.ident(parent);
        try b.floats(&.{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0 });
    }
    /// One triangle: 3 vertices, 3 texcoords, one group.
    fn triangleBody(b: *Builder, material: []const u8) !void {
        try b.int(u16, 3);
        try b.int(u16, 3);
        try b.int(u16, 1);
        try b.floats(&.{ 0, 0, 0, 1, 0, 0, 0, 1, 0 });
        try b.floats(&.{ 0, 0, 1, 0, 0, 1 });
        try b.int(u16, 1);
        try b.ident(material);
        for (0..3) |i| {
            try b.int(u16, @intCast(i));
            try b.int(u16, @intCast(i));
        }
    }
};

test "Storm3D 1.93: materials, nodes, textures, animation" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var b: Builder = .{};
    defer b.buf.deinit(testing.allocator);

    try b.header("Storm3D_SW", 1.93);
    try b.int(u16, 1);
    try b.lightingMaterial("hull", true);
    try b.int(u16, 4); // nodes
    try b.nodeHeader(0, "Scene Root", "");
    try b.nodeHeader(1, "body", "Scene Root");
    try b.ident("opaque");
    try b.int(u32, 6);
    try b.int(u32, 2);
    try b.ident("fdefiant");
    try b.int(u32, 0);
    try b.ident("fdefiantbump");
    try b.int(u32, 0x200);
    try b.ident("fdefiantb");
    try b.int(u16, 0);
    try b.triangleBody("hull");
    try b.int(u8, 1); // cull
    try b.int(u16, 0); // extra indices
    try b.nodeHeader(3, "redstrobe", "Scene Root");
    try b.nodeHeader(12, "steam", "Scene Root");
    try b.ident("steamsml");
    try b.int(u16, 2); // channels
    try b.ident("body");
    try b.int(u16, 2);
    try b.float(2.0);
    try b.int(u16, 0);
    try b.floats(&(@as([12]f32, @splat(1)) ++ @as([12]f32, @splat(2))));
    try b.ident("redstrobe");
    try b.int(u16, 3);
    try b.float(1.0);
    try b.int(u16, 5);
    try b.floats(&.{ 0, 1, 0 });
    try b.int(u16, 1); // animation refs
    try b.int(u8, 4);
    try b.ident("body");
    try b.ident("spin");
    try b.float(0.5);

    const sod = try parse(arena_state.allocator(), b.buf.items);
    try testing.expectEqual(@as(u16, 193), sod.version.hundredths);
    try testing.expect(!sod.warnings.any());
    try testing.expectEqual(@as(?u8, 1), sod.lighting_materials[0].flag);
    try testing.expectEqual(@as(usize, 4), sod.nodes.len);

    const mesh = sod.findNode("BODY").?.payload.mesh;
    try testing.expectEqualStrings("opaque", mesh.material);
    try testing.expectEqual(@as(usize, 2), mesh.textures.len);
    try testing.expectEqual(Texture.bump_map, mesh.textures[1].flags);
    try testing.expectEqualStrings("fdefiantb", mesh.alternate_texture);
    try testing.expectEqual([3]f32{ 1, 0, 0 }, mesh.vertices[1]);
    try testing.expectEqual(@as(u16, 2), mesh.groups[0].triangles[0][2].vertex);
    try testing.expect(mesh.cull_backfaces);

    try testing.expectEqual(NodeType.sprite, sod.nodes[2].type);
    try testing.expectEqualStrings("steamsml", sod.nodes[3].payload.emitter);
    try testing.expectEqual(@as(f32, 2), sod.channels[0].keys.transform[1][0]);
    try testing.expectEqual(@as(usize, 3), sod.channels[1].keys.scalar.len);
    try testing.expectEqual(@as(f32, 0.5), sod.animation_refs[0].time_offset);
}

test "StarTrekDB 1.4: texture materials, single texmat ident, no refs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var b: Builder = .{};
    defer b.buf.deinit(testing.allocator);

    try b.header("StarTrekDB", 1.4);
    try b.int(u16, 1);
    try b.ident("default");
    try b.ident("default");
    try b.raw(&.{ 0, 0, 0, 0, 2, 1, 2 });
    try b.int(u16, 1);
    try b.lightingMaterial("mat1", false);
    try b.int(u16, 1);
    try b.nodeHeader(1, "cube1", "");
    try b.ident("default");
    try b.triangleBody("mat1");
    try b.int(u8, 0);
    try b.int(u16, 0);
    try b.int(u16, 0); // channels

    const sod = try parse(arena_state.allocator(), b.buf.items);
    try testing.expect(!sod.warnings.any());
    try testing.expectEqualStrings("default", sod.texture_materials[0].texture);
    try testing.expectEqual([3]u8{ 2, 1, 2 }, sod.texture_materials[0].modes);
    try testing.expectEqual(@as(?u8, null), sod.lighting_materials[0].flag);
    const mesh = sod.nodes[0].payload.mesh;
    try testing.expectEqual(@as(usize, 0), mesh.textures.len);
    try testing.expect(!mesh.cull_backfaces);
}

test "StarTrekDB 1.2: polygons are fan-triangulated" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var b: Builder = .{};
    defer b.buf.deinit(testing.allocator);

    try b.header("StarTrekDB", 1.2);
    try b.int(u16, 0);
    try b.int(u16, 0);
    try b.int(u16, 1);
    try b.nodeHeader(1, "quad", "");
    try b.ident("tm");
    try b.ident("lm");
    try b.int(u16, 4); // vertices
    try b.int(u16, 1); // polygons
    try b.int(u16, 4); // texcoords
    try b.floats(&.{ 0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0 });
    try b.floats(&.{ 0, 0, 1, 0, 1, 1, 0, 1 });
    try b.int(u16, 4);
    for (0..4) |i| {
        try b.int(u16, @intCast(i));
        try b.int(u16, @intCast(i));
    }

    const sod = try parse(arena_state.allocator(), b.buf.items);
    try testing.expect(!sod.warnings.any());
    const tris = sod.nodes[0].payload.mesh.groups[0].triangles;
    try testing.expectEqual(@as(usize, 2), tris.len);
    try testing.expectEqual(@as(u16, 3), tris[1][2].vertex);
    try testing.expectEqual(@as(usize, 0), sod.channels.len);
}

test "transforms compose child then parent" {
    // Child: translate (1,0,0). Parent: rotate 90 degrees about Y
    // (x -> -z), then translate (0,0,10).
    const child: Transform = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 1, 0, 0 };
    const parent: Transform = .{ 0, 0, -1, 0, 1, 0, 1, 0, 0, 0, 0, 10 };
    const world = composeTransforms(child, parent);
    try testing.expectEqual([3]f32{ 0, 0, 9 }, transformPoint(world, .{ 0, 0, 0 }));
    try testing.expectEqual([3]f32{ 0, 0, 8 }, transformPoint(world, .{ 1, 0, 0 }));
    try testing.expectEqual([3]f32{ 0, 0, -1 }, transformVector(world, .{ 1, 0, 0 }));
}

test "errors" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectError(error.NotASod, parse(a, "hello"));
    try testing.expectError(error.UnsupportedVersion, parse(a, "StarTrekDB\x00\x00\x80\x3f\x00\x00"));
    try testing.expectError(error.Truncated, parse(a, "Storm3D_SW\x3d\x0a\xf7\x3f\x05\x00"));
    // Huge count with no data must not allocate.
    try testing.expectError(error.Truncated, parse(a, "Storm3D_SW\x3d\x0a\xf7\x3f\xff\xff"));
}
