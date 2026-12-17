//! Turns a parsed SOD into renderer-ready geometry: one vertex/index list
//! for the whole model, split into batches that share texture, blending,
//! culling and lighting material.
//!
//! Conventions: node transforms are baked in (model space). Storm3D is
//! left-handed with clockwise front faces (the Direct3D convention).
//! Mirroring Z turns that into a right-handed frame (+Y up) with
//! counter-clockwise front faces, so the vertex order is kept as is.
//! SOD meshes carry no normals; smooth normals are computed per original
//! vertex.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sod = @import("../formats/sod.zig");
const animation = @import("animation.zig");

pub const Vertex = extern struct {
    position: [3]f32,
    normal: [3]f32,
    uv: [2]f32,
};

pub const Blend = enum {
    @"opaque",
    /// Discard texels below an alpha threshold ("alphathreshold").
    alpha_test,
    /// Additive glow ("additive", "wormhole").
    additive,
    /// Alpha-blended over what is behind (planet atmospheres).
    alpha,
};

pub const Batch = struct {
    /// Texture name as written in the SOD (look up case-insensitively);
    /// empty when the mesh has none.
    texture: []const u8,
    blend: Blend,
    cull_backfaces: bool,
    /// Lighting material colours.
    ambient: [3]f32,
    diffuse: [3]f32,
    /// Lighting model 0 ("constant") is drawn unlit.
    unlit: bool,
    /// Lighting material named "team...": its diffuse colour is a
    /// placeholder replaced by the owning player's colour.
    team: bool = false,
    first_index: u32,
    index_count: u32,
    /// Mesh node the batch came from.
    node: []const u8,
    /// Index into `Model.chains` when the mesh is animated: its vertices
    /// are then in node-local space and need the chain's matrix.
    chain: ?u16 = null,
    /// Texture flipbook animation (sprite animation name) from the SOD's
    /// animation references; empty if none.
    uv_animation: []const u8 = "",
    /// A planet's atmosphere shell: turns against the planet and its
    /// texture swirls (turbulence).
    atmosphere: bool = false,
};

pub const Hardpoint = struct {
    name: []const u8,
    position: [3]f32,
    /// The node's forward (+z) axis, unit, model space.
    forward: [3]f32 = .{ 0, 0, 1 },
};

/// A type-3 SOD node: a sprite (by sprite-node name) at a point.
pub const SpriteNode = struct {
    name: []const u8,
    position: [3]f32,
    /// Under the model's "Damage" node: only shown when the ship is damaged.
    damage: bool = false,
    /// Which part of the damage tree: the "Damage" node's child it is
    /// under (see `DamageGroup`).
    group: DamageGroup = .general,
};

/// The children of a model's "Damage" node, one per ship system (game
/// names Engines, Life, Target, Shield, Sensors, Crew, Borg); effects
/// directly under "Damage" are `general`. Order follows sim HitTarget.
pub const DamageGroup = enum(u8) {
    general,
    engines,
    life_support,
    weapons,
    shield_generator,
    sensors,
    crew,
    borg,

    pub fn fromName(name: []const u8) DamageGroup {
        const map = [_]struct { []const u8, DamageGroup }{
            .{ "engines", .engines },         .{ "life", .life_support },        .{ "target", .weapons },
            .{ "shield", .shield_generator }, .{ "shields", .shield_generator }, .{ "sensors", .sensors },
            .{ "crew", .crew },               .{ "borg", .borg },
        };
        for (map) |e| if (std.ascii.eqlIgnoreCase(name, e[0])) return e[1];
        return .general;
    }
};

/// A type-12 SOD node: a particle emitter at a point, emitting along the
/// node's local +Z axis (model space, mirrored like the geometry).
pub const EmitterNode = struct {
    name: []const u8,
    position: [3]f32,
    direction: [3]f32,
    damage: bool = false,
    group: DamageGroup = .general,
};

pub const Model = struct {
    /// Transform chains of animated meshes (see Batch.chain).
    chains: []const animation.Chain,
    vertices: []const Vertex,
    emitters: []const EmitterNode,
    sprite_nodes: []const SpriteNode,
    indices: []const u32,
    batches: []const Batch,
    hardpoints: []const Hardpoint,
    bounds_min: [3]f32,
    bounds_max: [3]f32,
    /// LOD numbers present in the file (1 = most detailed), ascending.
    lods: []const u8,

    pub fn triangleCount(self: *const Model) usize {
        return self.indices.len / 3;
    }

    pub fn radius(self: *const Model) f32 {
        var r: f32 = 0;
        for (0..3) |i| r = @max(r, @max(@abs(self.bounds_min[i]), @abs(self.bounds_max[i])));
        return r;
    }

    pub fn center(self: *const Model) [3]f32 {
        return .{
            (self.bounds_min[0] + self.bounds_max[0]) / 2,
            (self.bounds_min[1] + self.bounds_max[1]) / 2,
            (self.bounds_min[2] + self.bounds_max[2]) / 2,
        };
    }
};

pub const Options = struct {
    /// Keep only meshes in this LOD group (null: keep all). Falls back to
    /// the most detailed LOD the file has.
    lod: ?u8 = 1,
    /// Keep animated meshes in node space with transform chains. When
    /// false, everything is baked at its rest pose.
    animate: bool = false,
    /// Include meshes under the model's "Damage" node (e.g. Borg
    /// assimilation chunks), which the game shows only in that state.
    include_damage: bool = false,
};

/// The LOD group with the most geometry. Numbering varies between models
/// ("LOD1"/"LOD2" with 1 most detailed, or "lod0"/"lod1" with 1 most
/// detailed), so count instead of assuming. Null if the model has no LODs.
pub fn mostDetailedLod(file: *const sod.Sod) ?u8 {
    var counts: [10]usize = @splat(0);
    var any = false;
    for (file.nodes) |*node| {
        const mesh = switch (node.payload) {
            .mesh => |m| m,
            else => continue,
        };
        const n = lodOf(file, node) orelse continue;
        counts[n] += mesh.vertices.len;
        any = true;
    }
    if (!any) return null;
    return @intCast(std.mem.indexOfMax(usize, &counts));
}

/// `file` must outlive the model (names point into it).
/// Node indices in the order Storm3D visits them (ST3D_Node::
/// CountFacesRecursive 0x639980, ST3D_Mesh 0x633750): a node, then its
/// children. A node created while loading is put at the front of its
/// parent's child list (ST3D_Node ctor 0x638610, AddChild 0x638760), so
/// children come in reverse file order; so do the roots. Nodes whose
/// parent is missing count as roots.
pub fn treeOrder(arena: Allocator, file: *const sod.Sod) Allocator.Error![]u32 {
    const n = file.nodes.len;
    const parent = try arena.alloc(?u32, n);
    for (file.nodes, parent) |node, *pa| {
        pa.* = null;
        if (node.parent.len == 0) continue;
        for (file.nodes, 0..) |other, j| if (std.ascii.eqlIgnoreCase(other.name, node.parent)) {
            pa.* = @intCast(j);
            break;
        };
    }
    var out: std.ArrayList(u32) = .empty;
    try out.ensureTotalCapacity(arena, n);
    var stack: std.ArrayList(u32) = .empty;
    // Pushed in file order, so the last root (and below, the last
    // child) comes off the stack first.
    for (0..n) |i| if (parent[i] == null) try stack.append(arena, @intCast(i));
    const visited = try arena.alloc(bool, n);
    @memset(visited, false);
    while (stack.pop()) |i| {
        if (visited[i]) continue;
        visited[i] = true;
        out.appendAssumeCapacity(i);
        for (0..n) |j| if (parent[j] == i) try stack.append(arena, @intCast(j));
    }
    // Nodes in parent cycles.
    for (0..n) |i| if (!visited[i]) out.appendAssumeCapacity(@intCast(i));
    return out.items;
}

pub fn build(arena: Allocator, file: *const sod.Sod, options: Options) Allocator.Error!Model {
    var lods: std.ArrayList(u8) = .empty;
    for (file.nodes) |*node| {
        if (lodNumber(node.name)) |n| {
            if (std.mem.indexOfScalar(u8, lods.items, n) == null) try lods.append(arena, n);
        }
    }
    std.mem.sort(u8, lods.items, {}, std.sort.asc(u8));
    const wanted: ?u8 = if (options.lod) |want| blk: {
        if (lods.items.len == 0) break :blk null;
        if (std.mem.indexOfScalar(u8, lods.items, want) != null) break :blk want;
        break :blk lods.items[0];
    } else null;

    var vertices: std.ArrayList(Vertex) = .empty;
    var indices: std.ArrayList(u32) = .empty;
    var batches: std.ArrayList(Batch) = .empty;
    var hardpoints: std.ArrayList(Hardpoint) = .empty;
    var sprite_nodes: std.ArrayList(SpriteNode) = .empty;
    var emitters: std.ArrayList(EmitterNode) = .empty;
    var chains: std.ArrayList(animation.Chain) = .empty;
    var bmin: [3]f32 = @splat(std.math.inf(f32));
    var bmax: [3]f32 = @splat(-std.math.inf(f32));

    // Meshes go in the order Storm3D walks the node tree, so a face
    // limit shows them as the game does; everything else in file order.
    const tree = try treeOrder(arena, file);
    const file_order = try arena.alloc(u32, file.nodes.len);
    for (file_order, 0..) |*o, i| o.* = @intCast(i);
    for ([_]bool{ false, true }) |mesh_pass| for (if (mesh_pass) tree else file_order) |ni| {
        const node = &file.nodes[ni];
        if ((node.payload == .mesh) != mesh_pass) continue;
        const world = file.worldTransform(node);
        if (node.type == .null and isHardpoint(file, node)) {
            const at = mirror(sod.transformPoint(world, .{ 0, 0, 0 }));
            const tip = mirror(sod.transformPoint(world, .{ 0, 0, 1 }));
            var fwd: [3]f32 = .{ tip[0] - at[0], tip[1] - at[1], tip[2] - at[2] };
            const len = @sqrt(fwd[0] * fwd[0] + fwd[1] * fwd[1] + fwd[2] * fwd[2]);
            fwd = if (len > 1e-6) .{ fwd[0] / len, fwd[1] / len, fwd[2] / len } else .{ 0, 0, 1 };
            try hardpoints.append(arena, .{ .name = node.name, .position = at, .forward = fwd });
            continue;
        }
        if (node.type == .sprite) {
            if (wanted) |want| if (lodOf(file, node)) |n| if (n != want) continue;
            try sprite_nodes.append(arena, .{
                .name = node.name,
                .position = mirror(sod.transformPoint(world, .{ 0, 0, 0 })),
                .damage = underNode(file, node, "damage"),
                .group = damageGroup(file, node),
            });
            continue;
        }
        if (node.payload == .emitter) {
            if (wanted) |want| if (lodOf(file, node)) |n| if (n != want) continue;
            try emitters.append(arena, .{
                .name = node.payload.emitter,
                .position = mirror(sod.transformPoint(world, .{ 0, 0, 0 })),
                .direction = normalize(mirror(sod.transformVector(world, .{ 0, 0, 1 }))),
                .damage = underNode(file, node, "damage"),
                .group = damageGroup(file, node),
            });
            continue;
        }
        const mesh = switch (node.payload) {
            .mesh => |m| m,
            else => continue,
        };
        if (!options.include_damage and underNode(file, node, "damage")) continue;
        if (wanted) |want| {
            if (lodOf(file, node)) |n| if (n != want) continue;
        }

        // Animated meshes stay in node-local space; the renderer applies
        // the chain's matrix each frame.
        var chain: ?u16 = null;
        if (options.animate and animation.isAnimated(file, node)) {
            chain = @intCast(chains.items.len);
            try chains.append(arena, try animation.buildChain(arena, file, node));
        }
        const placement: sod.Transform = if (chain != null) sod.identity_transform else world;

        // Smooth normals per original vertex (model or node space).
        const positions = try arena.alloc([3]f32, mesh.vertices.len);
        for (positions, mesh.vertices) |*p, v| p.* = mirror(sod.transformPoint(placement, v));
        const normals = try arena.alloc([3]f32, mesh.vertices.len);
        @memset(normals, .{ 0, 0, 0 });
        for (mesh.groups) |g| for (g.triangles) |tri| {
            if (!validTriangle(mesh, tri)) continue;
            const a = positions[tri[0].vertex];
            const b = positions[tri[1].vertex];
            const c = positions[tri[2].vertex];
            const n = cross(sub(b, a), sub(c, a));
            for (tri) |corner| normals[corner.vertex] = add(normals[corner.vertex], n);
        };
        for (normals) |*n| n.* = normalize(n.*);

        const texture = meshTexture(file, &mesh);
        const blend = meshBlend(file, &mesh);
        for (mesh.groups) |g| {
            if (g.triangles.len == 0) continue;
            const lm = findLightingMaterial(file, g.lighting_material);
            const first: u32 = @intCast(indices.items.len);
            // De-duplicate (vertex, texcoord) corners within the group.
            var corner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
            for (g.triangles) |tri| {
                if (!validTriangle(mesh, tri)) continue;
                for (tri) |corner| {
                    const key = (@as(u32, corner.vertex) << 16) | corner.texcoord;
                    const gop = try corner_map.getOrPut(arena, key);
                    if (!gop.found_existing) {
                        gop.value_ptr.* = @intCast(vertices.items.len);
                        try vertices.append(arena, .{
                            .position = positions[corner.vertex],
                            .normal = normals[corner.vertex],
                            .uv = mesh.texcoords[corner.texcoord],
                        });
                        // Bounds always use the static (rest) placement.
                        const p = mirror(sod.transformPoint(world, mesh.vertices[corner.vertex]));
                        for (0..3) |i| {
                            bmin[i] = @min(bmin[i], p[i]);
                            bmax[i] = @max(bmax[i], p[i]);
                        }
                    }
                    try indices.append(arena, gop.value_ptr.*);
                }
            }
            const count: u32 = @intCast(indices.items.len - first);
            if (count == 0) continue;
            try batches.append(arena, .{
                .texture = texture,
                .blend = blend,
                .cull_backfaces = mesh.cull_backfaces,
                .ambient = if (lm) |m| m.ambient else .{ 0.3, 0.3, 0.3 },
                .diffuse = if (lm) |m| m.diffuse else .{ 1, 1, 1 },
                .unlit = if (lm) |m| m.lighting_model == 0 else false,
                .team = std.ascii.startsWithIgnoreCase(g.lighting_material, "team"),
                .first_index = first,
                .index_count = count,
                .node = node.name,
                .chain = chain,
                .uv_animation = uvAnimationFor(file, node.name),
            });
        }
    };

    // Effect models may have only sprites and emitters; include them.
    for (sprite_nodes.items) |n| for (0..3) |i| {
        bmin[i] = @min(bmin[i], n.position[i]);
        bmax[i] = @max(bmax[i], n.position[i]);
    };
    for (emitters.items) |n| for (0..3) |i| {
        bmin[i] = @min(bmin[i], n.position[i]);
        bmax[i] = @max(bmax[i], n.position[i]);
    };
    if (bmin[0] > bmax[0]) {
        bmin = .{ 0, 0, 0 };
        bmax = .{ 0, 0, 0 };
    }
    return .{
        .chains = chains.items,
        .vertices = vertices.items,
        .sprite_nodes = sprite_nodes.items,
        .emitters = emitters.items,
        .indices = indices.items,
        .batches = batches.items,
        .hardpoints = hardpoints.items,
        .bounds_min = bmin,
        .bounds_max = bmax,
        .lods = lods.items,
    };
}

/// Base texture: the first texture for Storm3D >= 1.7, else the texture of
/// the named texture material.
pub fn meshTexture(file: *const sod.Sod, mesh: *const sod.Mesh) []const u8 {
    for (mesh.textures) |t| {
        if (t.flags & sod.Texture.bump_map == 0) return t.name;
    }
    for (file.texture_materials) |tm| {
        if (std.ascii.eqlIgnoreCase(tm.name, mesh.material)) return tm.texture;
    }
    return "";
}

/// A mesh's blending. Storm3D >= 1.7 names it (`blendFor`); older files
/// name a texture material, whose second mode is 2 for glowing effects
/// (the mining beam's "Wtractor", plasma, gates; nearly every hull uses
/// 1), drawn additive.
pub fn meshBlend(file: *const sod.Sod, mesh: *const sod.Mesh) Blend {
    const named = blendFor(mesh.material);
    if (named != .@"opaque" or mesh.textures.len > 0) return named;
    for (file.texture_materials) |tm| {
        if (std.ascii.eqlIgnoreCase(tm.name, mesh.material)) return if (tm.modes[1] == 2) .additive else .@"opaque";
    }
    return named;
}

pub fn blendFor(material: []const u8) Blend {
    if (std.ascii.eqlIgnoreCase(material, "additive") or std.ascii.eqlIgnoreCase(material, "wormhole")) return .additive;
    if (std.ascii.eqlIgnoreCase(material, "alphathreshold")) return .alpha_test;
    return .@"opaque";
}

fn findLightingMaterial(file: *const sod.Sod, name: []const u8) ?*const sod.LightingMaterial {
    for (file.lighting_materials) |*m| {
        if (std.ascii.eqlIgnoreCase(m.name, name)) return m;
    }
    return null;
}

/// "LOD2", "lod1" -> 2, 1.
pub fn lodNumber(name: []const u8) ?u8 {
    if (name.len != 4 or !std.ascii.startsWithIgnoreCase(name, "lod")) return null;
    if (!std.ascii.isDigit(name[3])) return null;
    return name[3] - '0';
}

/// LOD number of the nearest LOD node at or above `node`.
fn lodOf(file: *const sod.Sod, node: *const sod.Node) ?u8 {
    var current = node;
    var depth: usize = 0;
    while (depth < 64) : (depth += 1) {
        if (lodNumber(current.name)) |n| return n;
        current = file.parentOf(current) orelse return null;
    }
    return null;
}

/// The child of "Damage" that `node` is under (or is), as a group.
fn damageGroup(file: *const sod.Sod, node: *const sod.Node) DamageGroup {
    var current = node;
    var depth: usize = 0;
    while (file.parentOf(current)) |parent| : (depth += 1) {
        if (depth == 64) return .general;
        if (std.ascii.eqlIgnoreCase(parent.name, "damage")) return DamageGroup.fromName(current.name);
        current = parent;
    }
    return .general;
}

fn underNode(file: *const sod.Sod, node: *const sod.Node, ancestor: []const u8) bool {
    var current = node;
    var depth: usize = 0;
    while (file.parentOf(current)) |parent| : (depth += 1) {
        if (depth == 64) return false;
        if (std.ascii.eqlIgnoreCase(parent.name, ancestor)) return true;
        current = parent;
    }
    return false;
}

fn uvAnimationFor(file: *const sod.Sod, node_name: []const u8) []const u8 {
    for (file.animation_refs) |r| {
        if (std.ascii.eqlIgnoreCase(r.node, node_name)) return r.animation;
    }
    return "";
}

/// A null node under a hardpoints node: "hardpoints", but some models
/// have "hardpoints_1" or "yard_hardpoints" (Storm3D finds hardpoints
/// by name wherever they are).
fn isHardpoint(file: *const sod.Sod, node: *const sod.Node) bool {
    var cur = node;
    while (file.parentOf(cur)) |parent| : (cur = parent) {
        if (std.ascii.findIgnoreCase(parent.name, "hardpoint") != null) return true;
    }
    return false;
}

fn validTriangle(mesh: sod.Mesh, tri: [3]sod.Corner) bool {
    for (tri) |c| {
        if (c.vertex >= mesh.vertices.len or c.texcoord >= mesh.texcoords.len) return false;
    }
    return true;
}

fn mirror(p: [3]f32) [3]f32 {
    return .{ p[0], p[1], -p[2] };
}

fn sub(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn add(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn cross(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn normalize(v: [3]f32) [3]f32 {
    const len = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    if (len < 1e-12) return .{ 0, 1, 0 };
    return .{ v[0] / len, v[1] / len, v[2] / len };
}

const testing = std.testing;

fn makeNode(name: []const u8, parent: []const u8, payload: sod.Node.Payload, transform: sod.Transform) sod.Node {
    return .{
        .type = switch (payload) {
            .mesh => .mesh,
            .emitter => .emitter,
            .none => .null,
        },
        .name = name,
        .parent = parent,
        .transform = transform,
        .payload = payload,
    };
}

test "build: LOD selection, mirroring, batches, hardpoints" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const tri = [_][3]sod.Corner{.{ .{ .vertex = 0, .texcoord = 0 }, .{ .vertex = 1, .texcoord = 1 }, .{ .vertex = 2, .texcoord = 2 } }};
    const mesh: sod.Mesh = .{
        .material = "opaque",
        .textures = &.{ .{ .name = "fdestroy" }, .{ .name = "fdestroybump", .flags = sod.Texture.bump_map } },
        .vertices = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } },
        .texcoords = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 } },
        .groups = &.{.{ .lighting_material = "hull", .triangles = &tri }},
        .cull_backfaces = true,
    };
    var additive = mesh;
    additive.material = "additive";
    const shifted: sod.Transform = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 5 };

    const file: sod.Sod = .{
        .version = .{ .magic = .storm3d_sw, .hundredths = 193 },
        .texture_materials = &.{},
        .lighting_materials = &.{.{
            .name = "hull",
            .ambient = .{ 0.1, 0.1, 0.1 },
            .diffuse = .{ 0.9, 0.9, 0.9 },
            .specular = .{ 0, 0, 0 },
            .specular_power = 10,
            .lighting_model = 2,
            .flag = 1,
        }},
        .nodes = &.{
            makeNode("Scene Root", "", .none, sod.identity_transform),
            makeNode("LOD1", "Scene Root", .none, shifted),
            makeNode("hull_hi", "LOD1", .{ .mesh = mesh }, sod.identity_transform),
            makeNode("glow", "LOD1", .{ .mesh = additive }, sod.identity_transform),
            makeNode("LOD2", "Scene Root", .none, sod.identity_transform),
            makeNode("hull_lo", "LOD2", .{ .mesh = mesh }, sod.identity_transform),
            makeNode("hardpoints", "Scene Root", .none, sod.identity_transform),
            makeNode("hp01", "hardpoints", .none, shifted),
        },
        .channels = &.{},
        .animation_refs = &.{},
        .warnings = .{},
    };

    const m = try build(a, &file, .{ .lod = 1 });
    try testing.expectEqualSlices(u8, &.{ 1, 2 }, m.lods);
    try testing.expectEqual(@as(usize, 2), m.batches.len);
    try testing.expectEqual(@as(usize, 2), m.triangleCount());
    try testing.expectEqualStrings("fdestroy", m.batches[0].texture);
    // Storm3D's tree order: LOD1's later child comes first.
    try testing.expectEqual(Blend.additive, m.batches[0].blend);
    try testing.expectEqualStrings("glow", m.batches[0].node);
    try testing.expectEqual(Blend.@"opaque", m.batches[1].blend);
    try testing.expectEqual([3]f32{ 0.9, 0.9, 0.9 }, m.batches[0].diffuse);
    // LOD1's transform moves z to 5; mirroring makes it -5.
    try testing.expectEqual(@as(f32, -5), m.vertices[0].position[2]);
    try testing.expectEqual(@as(f32, -5), m.bounds_min[2]);
    // Winding is kept; after mirroring, (0,0)->(1,0)->(0,1) is
    // counter-clockwise seen from +Z, so the normal points to +Z.
    try testing.expectEqual([3]f32{ 0, 0, -5 }, m.vertices[m.indices[0]].position);
    try testing.expectApproxEqAbs(@as(f32, 1), m.vertices[0].normal[2], 1e-6);
    try testing.expectEqual(@as(usize, 1), m.hardpoints.len);
    try testing.expectEqual([3]f32{ 0, 0, -5 }, m.hardpoints[0].position);

    const all = try build(a, &file, .{ .lod = null });
    try testing.expectEqual(@as(usize, 3), all.batches.len);
    const fallback = try build(a, &file, .{ .lod = 7 });
    try testing.expectEqual(@as(usize, 2), fallback.batches.len);
}

test "treeOrder: node first, children in reverse file order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const file: sod.Sod = .{
        .version = .{ .magic = .storm3d_sw, .hundredths = 193 },
        .texture_materials = &.{},
        .lighting_materials = &.{},
        .nodes = &.{
            makeNode("root", "", .none, sod.identity_transform),
            makeNode("a", "root", .none, sod.identity_transform),
            makeNode("a1", "a", .none, sod.identity_transform),
            makeNode("b", "root", .none, sod.identity_transform),
            makeNode("a2", "a", .none, sod.identity_transform),
            makeNode("orphan", "missing", .none, sod.identity_transform),
        },
        .channels = &.{},
        .animation_refs = &.{},
        .warnings = .{},
    };
    // Roots: orphan (last) first. root -> b, a -> a2, a1.
    try testing.expectEqualSlices(u32, &.{ 5, 0, 3, 1, 4, 2 }, try treeOrder(a, &file));
}

test "lod names and blend modes" {
    try testing.expectEqual(@as(?u8, 2), lodNumber("LOD2"));
    try testing.expectEqual(@as(?u8, 1), lodNumber("lod1"));
    try testing.expectEqual(@as(?u8, null), lodNumber("lods"));
    try testing.expectEqual(Blend.alpha_test, blendFor("alphathreshold"));
    try testing.expectEqual(Blend.@"opaque", blendFor("default"));
}

/// The background box the game builds for a background named without
/// ".sod" (CreateBackgroundDatabase 0x591240 / CreateBackgroundFace
/// 0x590f10): six 200-unit squares, face i textured with "<name><i>" over
/// its whole picture (clamped), in the order +z, +x, -z, -x, +y, -y; each
/// face's corners run top-left, top-right, bottom-right, bottom-left with
/// texture coordinates (0,0), (1,0), (1,1), (0,1); v counts from the top
/// of the picture, as for SOD texture coordinates.
pub fn backgroundBox(arena: Allocator, name: []const u8) !Model {
    const p = 100.0;
    const faces = [6][4][3]f32{
        .{ .{ -p, p, p }, .{ p, p, p }, .{ p, -p, p }, .{ -p, -p, p } },
        .{ .{ p, p, p }, .{ p, p, -p }, .{ p, -p, -p }, .{ p, -p, p } },
        .{ .{ p, p, -p }, .{ -p, p, -p }, .{ -p, -p, -p }, .{ p, -p, -p } },
        .{ .{ -p, p, -p }, .{ -p, p, p }, .{ -p, -p, p }, .{ -p, -p, -p } },
        .{ .{ -p, p, -p }, .{ p, p, -p }, .{ p, p, p }, .{ -p, p, p } },
        .{ .{ -p, -p, p }, .{ p, -p, p }, .{ p, -p, -p }, .{ -p, -p, -p } },
    };
    const uvs = [4][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } };
    const vertices = try arena.alloc(Vertex, 24);
    const indices = try arena.alloc(u32, 36);
    const batches = try arena.alloc(Batch, 6);
    for (faces, 0..) |face, f| {
        for (face, 0..) |corner, k| {
            // Storm3D space to ours, as for SOD geometry.
            vertices[f * 4 + k] = .{ .position = mirror(corner), .normal = .{ 0, 0, 0 }, .uv = uvs[k] };
        }
        const b: u32 = @intCast(f * 4);
        for ([_]u32{ 0, 1, 2, 0, 2, 3 }, 0..) |c, k| indices[f * 6 + k] = b + c;
        batches[f] = .{
            .texture = try std.fmt.allocPrint(arena, "{s}{d}", .{ name, f }),
            .blend = .@"opaque",
            .cull_backfaces = false,
            .ambient = .{ 1, 1, 1 },
            .diffuse = .{ 0, 0, 0 },
            .unlit = true,
            .first_index = @intCast(f * 6),
            .index_count = 6,
            .node = "background",
        };
    }
    return .{
        .chains = &.{},
        .vertices = vertices,
        .emitters = &.{},
        .sprite_nodes = &.{},
        .indices = indices,
        .batches = batches,
        .hardpoints = &.{},
        .bounds_min = .{ -p, -p, -p },
        .bounds_max = .{ p, p, p },
        .lods = &.{},
    };
}

/// Planet geometry as the game builds it (Planet_Database 0x595670) in
/// place of the planet's SOD: spheres of latitude/longitude bands
/// (GroundMesh), `radius` being the SOD's bounding radius.
/// - `ground_distance` > 0: ground at radius - ground_distance, two
///   hemispheres of longitude (0..180 deg with `<ground>1`, 180..360 deg
///   with `<ground>2`, each texture wrapping pole to pole), and an
///   atmosphere shell at `radius` with the whole `atmosphere` texture
///   around it, alpha-blended.
/// - -1 <= ground_distance <= 0: the ground only (at radius -
///   ground_distance).
/// - ground_distance < -1: the atmosphere shell only, opaque (gas giants).
/// `step` is the band size in radians; the game picks it by distance
/// (pi/64 close up, at most pi/4).
pub fn planet(arena: Allocator, radius: f32, ground_distance: f32, ground: []const u8, atmosphere: []const u8, step: f32) !Model {
    const pi = std.math.pi;
    const rows: u32 = @intFromFloat(@max(@round(pi / step), 2));
    // Columns per quarter of longitude.
    const qcols: u32 = @intFromFloat(@max(@round(pi / 2.0 / step), 1));
    var vertices: std.ArrayList(Vertex) = .empty;
    var indices: std.ArrayList(u32) = .empty;
    var batches: std.ArrayList(Batch) = .empty;
    // GroundMesh(radius, first quarter, quarters): each quarter of
    // longitude is its own grid (its texture coordinates differ at the
    // shared edge).
    const Part = struct { radius: f32, q0: u32, quarters: u32, texture: []const u8, blend: Blend, atmosphere: bool = false };
    var parts: [3]Part = undefined;
    var n: usize = 0;
    const has_ground = ground_distance >= -1;
    const has_atmosphere = ground_distance > 0 or ground_distance < -1;
    if (has_ground) {
        const r = radius - ground_distance;
        parts[n] = .{ .radius = r, .q0 = 0, .quarters = 2, .texture = try std.fmt.allocPrint(arena, "{s}1", .{ground}), .blend = .@"opaque" };
        parts[n + 1] = .{ .radius = r, .q0 = 2, .quarters = 2, .texture = try std.fmt.allocPrint(arena, "{s}2", .{ground}), .blend = .@"opaque" };
        n += 2;
    }
    if (has_atmosphere) {
        parts[n] = .{ .radius = radius, .q0 = 0, .quarters = 4, .texture = atmosphere, .blend = if (has_ground) .alpha else .@"opaque", .atmosphere = true };
        n += 1;
    }
    var max_r: f32 = 0;
    for (parts[0..n]) |part| {
        max_r = @max(max_r, part.radius);
        const first: u32 = @intCast(indices.items.len);
        // GroundMesh::mSetUVs (tables from sInitAngleTables): v runs pole
        // to pole; u is the longitude over the part's span. Only within
        // 45 degrees of a pole is u pulled towards its quarter's centre,
        // by 1 - (angle from the pole) / 45 degrees (fully at the pole);
        // the band around the equator is not, so quarters meet there
        // without a seam.
        const scale = 4 / @as(f32, @floatFromInt(part.quarters));
        for (part.q0..part.q0 + part.quarters) |q| {
            const base: u32 = @intCast(vertices.items.len);
            const centre = (2 * @as(f32, @floatFromInt(q)) + 1) / 8;
            for (0..rows + 1) |i| {
                const v = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(rows));
                const theta = v * pi; // from the north pole
                const cap = pi / 4.0;
                const f = @min(@min(theta, pi - theta) / cap, 1);
                for (0..qcols + 1) |j| {
                    const phi = (@as(f32, @floatFromInt(q)) + @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(qcols))) * pi / 2;
                    const u = scale * (f * phi / (2 * pi) + (1 - f) * centre) - scale * @as(f32, @floatFromInt(part.q0)) / 4;
                    // Storm3D space (y up), then to ours as for SOD geometry.
                    const dir: [3]f32 = .{ @sin(theta) * @sin(phi), @cos(theta), @sin(theta) * @cos(phi) };
                    const p = mirror(.{ dir[0] * part.radius, dir[1] * part.radius, dir[2] * part.radius });
                    try vertices.append(arena, .{ .position = p, .normal = mirror(dir), .uv = .{ u, v } });
                }
            }
            const stride = qcols + 1;
            for (0..rows) |i| for (0..qcols) |j| {
                const a = base + @as(u32, @intCast(i)) * stride + @as(u32, @intCast(j));
                const quad = [_]u32{ a, a + stride, a + 1, a + 1, a + stride, a + stride + 1 };
                // Counter-clockwise seen from outside.
                var tri: usize = 0;
                while (tri < 6) : (tri += 3) {
                    var t = quad[tri..][0..3].*;
                    const p0 = vertices.items[t[0]].position;
                    const p1 = vertices.items[t[1]].position;
                    const p2 = vertices.items[t[2]].position;
                    const nrm = cross(sub(p1, p0), sub(p2, p0));
                    const mid = add(add(p0, p1), p2);
                    if (nrm[0] * mid[0] + nrm[1] * mid[1] + nrm[2] * mid[2] < 0) std.mem.swap(u32, &t[1], &t[2]);
                    try indices.appendSlice(arena, &t);
                }
            };
        }
        try batches.append(arena, .{
            .texture = part.texture,
            .blend = part.blend,
            .cull_backfaces = true,
            .ambient = .{ 0.25, 0.25, 0.25 },
            .diffuse = .{ 1, 1, 1 },
            .unlit = false,
            .first_index = first,
            .index_count = @intCast(indices.items.len - first),
            .node = "planet",
            .atmosphere = part.atmosphere,
        });
    }
    return .{
        .chains = &.{},
        .vertices = vertices.items,
        .emitters = &.{},
        .sprite_nodes = &.{},
        .indices = indices.items,
        .batches = batches.items,
        .hardpoints = &.{},
        .bounds_min = .{ -max_r, -max_r, -max_r },
        .bounds_max = .{ max_r, max_r, max_r },
        .lods = &.{},
    };
}

test planet {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Default planet: two ground hemispheres and a blended atmosphere.
    const m = try planet(a, 300, 3, "PB_CLSSM", "PA_ECFR0", std.math.pi / 8.0);
    try std.testing.expectEqual(3, m.batches.len);
    try std.testing.expectEqualStrings("PB_CLSSM1", m.batches[0].texture);
    try std.testing.expectEqualStrings("PB_CLSSM2", m.batches[1].texture);
    try std.testing.expectEqual(Blend.alpha, m.batches[2].blend);
    try std.testing.expect(m.batches[2].atmosphere and !m.batches[0].atmosphere);
    // u spans the hemisphere's texture at the equator and meets the
    // quarter's centre at the poles.
    // pi/8 bands: 8 rows, 4 columns per quarter, 2 quarters.
    for (m.vertices[0 .. 2 * 9 * 5]) |vx| try std.testing.expect(vx.uv[0] >= -1e-4 and vx.uv[0] <= 1 + 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), m.vertices[0].uv[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 297), @sqrt(dot(m.vertices[5].position, m.vertices[5].position)), 1e-3);
    // Every triangle faces outwards.
    var i: usize = 0;
    while (i < m.indices.len) : (i += 3) {
        const p0 = m.vertices[m.indices[i]].position;
        const p1 = m.vertices[m.indices[i + 1]].position;
        const p2 = m.vertices[m.indices[i + 2]].position;
        const nrm = cross(sub(p1, p0), sub(p2, p0));
        try std.testing.expect(dot(nrm, add(add(p0, p1), p2)) >= -1e-3);
    }
    // Gas giant: the atmosphere only, opaque.
    const g = try planet(a, 300, -100, "", "PB_CLSSJ", std.math.pi / 8.0);
    try std.testing.expectEqual(1, g.batches.len);
    try std.testing.expectEqual(Blend.@"opaque", g.batches[0].blend);
    // Ground distance 0: the ground only.
    try std.testing.expectEqual(2, (try planet(a, 300, 0, "PB_CLSSD", "PA_ECFR0", std.math.pi / 8.0)).batches.len);
}

test backgroundBox {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const m = try backgroundBox(arena.allocator(), "mbgx");
    try std.testing.expectEqual(6, m.batches.len);
    try std.testing.expectEqualStrings("mbgx5", m.batches[5].texture);
    // Face 0 (+z in Storm3D) is at -z here; its first corner has uv (0,0).
    try std.testing.expectEqual([3]f32{ -100, 100, -100 }, m.vertices[0].position);
    try std.testing.expectEqual([2]f32{ 0, 0 }, m.vertices[0].uv);
}

test "old texture materials with mode 2 draw additive" {
    const tms = [_]sod.TextureMaterial{
        .{ .name = "glow", .texture = "g", .unknown = 0, .modes = .{ 2, 2, 2 } },
        .{ .name = "hull", .texture = "h", .unknown = 0, .modes = .{ 2, 1, 2 } },
    };
    var file: sod.Sod = undefined;
    file.texture_materials = &tms;
    var mesh: sod.Mesh = undefined;
    mesh.textures = &.{};
    mesh.material = "glow";
    try testing.expectEqual(Blend.additive, meshBlend(&file, &mesh));
    mesh.material = "hull";
    try testing.expectEqual(Blend.@"opaque", meshBlend(&file, &mesh));
    mesh.material = "additive";
    try testing.expectEqual(Blend.additive, meshBlend(&file, &mesh));
}
