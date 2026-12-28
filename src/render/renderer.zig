//! sokol_gfx renderer for SOD models and debug lines.
//!
//! Call `Renderer.init` after `sg.setup`. Models are uploaded once into
//! immutable buffers (`GpuModel`); textures are decoded, mipmapped and
//! cached by name on first use. Draw solid geometry for every model first,
//! then additive geometry, so glows blend over everything.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sg = @import("sokol").gfx;
const armada = @import("armada");
const math = armada.math;
const model_fmt = armada.model;
const shaders = @import("shaders.zig");

pub const Phase = enum { solid, additive };

pub const Light = struct {
    /// Unit direction towards the light, world space.
    direction: math.Vec3 = math.normalize(.{ 0.4, 0.8, 0.5 }),
    ambient: [3]f32 = .{ 0.35, 0.35, 0.4 },
    diffuse: [3]f32 = .{ 1.0, 0.97, 0.9 },
    /// A second directional light (unit direction towards it) and its
    /// colour; black: none.
    direction2: math.Vec3 = .{ 0, 1, 0 },
    diffuse2: [3]f32 = .{ 0, 0, 0 },
    direction3: math.Vec3 = .{ 0, 1, 0 },
    diffuse3: [3]f32 = .{ 0, 0, 0 },
    /// Nearby nebulae's glow, folded into one directional light (unit
    /// direction towards it); black: none.
    direction4: math.Vec3 = .{ 0, 1, 0 },
    diffuse4: [3]f32 = .{ 0, 0, 0 },
    /// Player colour for team-coloured surfaces.
    team: [3]f32 = .{ 0.9, 0.9, 0.9 },
    /// Scene time in seconds, for texture flipbooks.
    time: f32 = 0,
    /// Planet atmosphere batches: extra turn about the model's y axis
    /// (radians) and, when set, the turbulence time in seconds.
    atmosphere_yaw: f32 = 0,
    /// Planet atmosphere batches' material (Planet_Database::
    /// SetAtmosphereTint): ambient tint x 0.5, diffuse tint x 0.75.
    atmosphere_tint: [3]f32 = .{ 1, 1, 1 },
    turbulence: ?f32 = null,
    /// Ghost: every part drawn unlit and added onto the scene in this
    /// colour (placement previews); drawn in the additive phase only.
    ghost: ?[3]f32 = null,
    /// Below 1: the whole model drawn lit but see-through at this opacity
    /// (PlaceHolderInstance::ComputeFadeOut halves it for build sites);
    /// drawn in the additive phase only.
    opacity: f32 = 1,
    /// A station under construction: only its first `face_limit` faces,
    /// in model order, are drawn (ST3D_Instance::SetRenderFaceLimit, set
    /// by BuildingEffect::Render 0x469660).
    face_limit: ?u32 = null,
};

pub const LineVertex = extern struct {
    position: [3]f32,
    color: [4]f32,
};

pub const GpuBatch = struct {
    view: sg.View,
    blend: model_fmt.Blend,
    cull: bool,
    ambient: [3]f32,
    diffuse: [3]f32,
    unlit: bool,
    team: bool = false,
    first: u32,
    count: u32,
    /// Animated mesh: index into the chain matrices passed to drawModel.
    chain: ?u16 = null,
    /// Texture flipbook, resolved at upload.
    uv_animation: ?*const armada.sprites.Animation = null,
    /// Planet atmosphere (see `Light.atmosphere_yaw`, `Light.turbulence`).
    atmosphere: bool = false,
};

pub const GpuModel = struct {
    vbuf: sg.Buffer,
    ibuf: sg.Buffer,
    batches: []GpuBatch,
    radius: f32,
    center: math.Vec3,
    /// Half the bounding box's size on each axis (model units).
    half_extent: math.Vec3 = .{ 0, 0, 0 },

    /// Number of faces of a model (its index buffer holds triangles).
    pub fn faceCount(gpu: *const GpuModel) u32 {
        var n: u32 = 0;
        for (gpu.batches) |b| n = @max(n, (b.first + b.count) / 3);
        return n;
    }

    pub fn deinit(self: *GpuModel, gpa: Allocator) void {
        if (self.batches.len > 0) {
            sg.destroyBuffer(self.vbuf);
            sg.destroyBuffer(self.ibuf);
        }
        gpa.free(self.batches);
        self.* = undefined;
    }
};

pub const Lines = struct {
    buf: sg.Buffer,
    count: u32,

    pub fn deinit(self: *Lines) void {
        if (self.count > 0) sg.destroyBuffer(self.buf);
        self.* = undefined;
    }
};

pub const Texture = struct {
    image: sg.Image,
    view: sg.View,
    width: f32,
    height: f32,
};

pub const BillboardVertex = extern struct {
    center: [3]f32,
    corner: [2]f32,
    uv: [2]f32,
    color: [4]f32,
};

/// One sprite to draw as a camera-facing quad.
pub const BillboardInstance = struct {
    position: math.Vec3,
    /// Width and height in world units.
    size: [2]f32,
    sprite: armada.sprites.Sprite,
    color: [4]f32 = .{ 1, 1, 1, 1 },
    /// Blinking / colour cycling; null = static. Must outlive the buffers.
    animation: ?*const armada.sprites.Animation = null,
    /// Fade group (0 = none): `drawBillboardsFaded` scales each group's
    /// brightness, e.g. per nebula.
    group: u16 = 0,
};

pub const ParticleVertex = extern struct {
    start: [3]f32,
    corner: [2]f32,
    uv: [2]f32,
    color: [4]f32,
    velocity: [3]f32,
    /// phase, lifespan, start size, growth per second.
    params: [4]f32,
};

/// An emitter to expand into stateless particles.
pub const ParticleEmitter = struct {
    position: math.Vec3,
    /// Unit emission direction (spray).
    direction: math.Vec3,
    def: armada.sprites.Emitter,
    /// Scales distances, speeds and sizes (object scale).
    scale: f32 = 1,
    seed: u64 = 0,
};

pub const GpuBillboards = struct {
    buf: sg.Buffer,
    batches: []Batch,

    pub const Batch = struct {
        view: sg.View,
        blend: armada.sprites.Blend,
        animation: ?*const armada.sprites.Animation,
        first: u32,
        count: u32,
        group: u16 = 0,
    };

    pub fn deinit(self: *GpuBillboards, gpa: Allocator) void {
        if (self.batches.len > 0) sg.destroyBuffer(self.buf);
        gpa.free(self.batches);
        self.* = undefined;
    }
};

pub const Renderer = struct {
    gpa: Allocator,
    zero_to_one_depth: bool,
    /// [blend][cull]
    model_pipelines: [4][2]sg.Pipeline,
    line_pipeline: sg.Pipeline,
    /// Background box: no depth test or write, two-sided.
    sky_pipeline: sg.Pipeline,
    /// Indexed by armada.sprites.Blend.
    billboard_pipelines: [3]sg.Pipeline,
    particle_pipelines: [3]sg.Pipeline,
    /// World quads (beams, shots): additive, no depth write.
    quad_pipeline: sg.Pipeline,
    plane_pipeline: sg.Pipeline,
    /// Shaders behind the pipelines, destroyed with them (the shell makes
    /// a new renderer for every mission; the pools are small).
    gpu_shaders: [5]sg.Shader = @splat(.{}),
    sampler: sg.Sampler,
    /// Clamped, for skybox faces (no seams at the edges).
    sky_sampler: sg.Sampler,
    white: Texture,
    textures: std.StringHashMapUnmanaged(Texture) = .empty,
    missing_textures: u32 = 0,

    pub fn init(gpa: Allocator) Renderer {
        const backend = sg.queryBackend();
        const model_shader = sg.makeShader(shaders.modelShader(backend));
        const line_shader = sg.makeShader(shaders.lineShader(backend));

        var self: Renderer = .{
            .gpa = gpa,
            .zero_to_one_depth = switch (backend) {
                .GLCORE, .GLES3 => false,
                else => true,
            },
            .model_pipelines = undefined,
            .line_pipeline = undefined,
            .sky_pipeline = undefined,
            .billboard_pipelines = undefined,
            .particle_pipelines = undefined,
            .quad_pipeline = undefined,
            .plane_pipeline = undefined,
            .sampler = sg.makeSampler(.{
                .min_filter = .LINEAR,
                .mag_filter = .LINEAR,
                .mipmap_filter = .LINEAR,
                .wrap_u = .REPEAT,
                .wrap_v = .REPEAT,
                .max_anisotropy = 8,
                .label = "model-sampler",
            }),
            .sky_sampler = sg.makeSampler(.{
                .min_filter = .LINEAR,
                .mag_filter = .LINEAR,
                .mipmap_filter = .LINEAR,
                .wrap_u = .CLAMP_TO_EDGE,
                .wrap_v = .CLAMP_TO_EDGE,
                .label = "sky-sampler",
            }),
            .white = undefined,
        };

        for (std.enums.values(model_fmt.Blend)) |blend| {
            for ([_]bool{ false, true }) |cull| {
                var desc: sg.PipelineDesc = .{
                    .shader = model_shader,
                    .index_type = .UINT32,
                    .cull_mode = if (cull) .BACK else .NONE,
                    .face_winding = .CCW,
                    .depth = .{ .compare = .LESS_EQUAL, .write_enabled = blend != .additive and blend != .alpha },
                    .label = "model",
                };
                desc.layout.attrs[shaders.attr_position] = .{ .offset = @offsetOf(model_fmt.Vertex, "position"), .format = .FLOAT3 };
                desc.layout.attrs[shaders.attr_normal] = .{ .offset = @offsetOf(model_fmt.Vertex, "normal"), .format = .FLOAT3 };
                desc.layout.attrs[shaders.attr_texcoord] = .{ .offset = @offsetOf(model_fmt.Vertex, "uv"), .format = .FLOAT2 };
                desc.layout.buffers[0].stride = @sizeOf(model_fmt.Vertex);
                if (blend == .additive) {
                    desc.colors[0].blend = .{
                        .enabled = true,
                        .src_factor_rgb = .SRC_ALPHA,
                        .dst_factor_rgb = .ONE,
                        .src_factor_alpha = .ZERO,
                        .dst_factor_alpha = .ONE,
                    };
                } else if (blend == .alpha) {
                    desc.colors[0].blend = .{
                        .enabled = true,
                        .src_factor_rgb = .SRC_ALPHA,
                        .dst_factor_rgb = .ONE_MINUS_SRC_ALPHA,
                        .src_factor_alpha = .ZERO,
                        .dst_factor_alpha = .ONE,
                    };
                }
                self.model_pipelines[@backingInt(blend)][@intFromBool(cull)] = sg.makePipeline(desc);
            }
        }

        var sky_desc: sg.PipelineDesc = .{
            .shader = model_shader,
            .index_type = .UINT32,
            .cull_mode = .NONE,
            .depth = .{ .compare = .ALWAYS, .write_enabled = false },
            .label = "sky",
        };
        sky_desc.layout.attrs[shaders.attr_position] = .{ .offset = @offsetOf(model_fmt.Vertex, "position"), .format = .FLOAT3 };
        sky_desc.layout.attrs[shaders.attr_normal] = .{ .offset = @offsetOf(model_fmt.Vertex, "normal"), .format = .FLOAT3 };
        sky_desc.layout.attrs[shaders.attr_texcoord] = .{ .offset = @offsetOf(model_fmt.Vertex, "uv"), .format = .FLOAT2 };
        sky_desc.layout.buffers[0].stride = @sizeOf(model_fmt.Vertex);
        self.sky_pipeline = sg.makePipeline(sky_desc);

        var line_desc: sg.PipelineDesc = .{
            .shader = line_shader,
            .primitive_type = .LINES,
            .depth = .{ .compare = .LESS_EQUAL, .write_enabled = false },
            .label = "lines",
        };
        line_desc.layout.attrs[shaders.attr_position] = .{ .offset = @offsetOf(LineVertex, "position"), .format = .FLOAT3 };
        line_desc.layout.attrs[shaders.attr_color] = .{ .offset = @offsetOf(LineVertex, "color"), .format = .FLOAT4 };
        line_desc.layout.buffers[0].stride = @sizeOf(LineVertex);
        line_desc.colors[0].blend = .{
            .enabled = true,
            .src_factor_rgb = .SRC_ALPHA,
            .dst_factor_rgb = .ONE_MINUS_SRC_ALPHA,
        };
        self.line_pipeline = sg.makePipeline(line_desc);

        const quad_shader = sg.makeShader(shaders.quadShader(backend));
        self.gpu_shaders[0] = model_shader;
        self.gpu_shaders[1] = line_shader;
        self.gpu_shaders[2] = quad_shader;
        var quad_desc: sg.PipelineDesc = .{
            .shader = quad_shader,
            .cull_mode = .NONE,
            .depth = .{ .compare = .LESS_EQUAL, .write_enabled = false },
            .label = "quad",
        };
        quad_desc.colors[0].blend = .{ .enabled = true, .src_factor_rgb = .SRC_ALPHA, .dst_factor_rgb = .ONE };
        self.quad_pipeline = sg.makePipeline(quad_desc);
        // The fog of war: over the sky and the grid, under everything else,
        // whatever the depth.
        quad_desc.depth.compare = .ALWAYS;
        quad_desc.label = "fog-plane";
        quad_desc.colors[0].blend = .{ .enabled = true, .src_factor_rgb = .SRC_ALPHA, .dst_factor_rgb = .ONE_MINUS_SRC_ALPHA, .src_factor_alpha = .ZERO, .dst_factor_alpha = .ONE };
        self.plane_pipeline = sg.makePipeline(quad_desc);

        const bb_shader = sg.makeShader(shaders.billboardShader(backend));
        self.gpu_shaders[3] = bb_shader;
        for (std.enums.values(armada.sprites.Blend)) |blend| {
            var desc: sg.PipelineDesc = .{
                .shader = bb_shader,
                .depth = .{ .compare = .LESS_EQUAL, .write_enabled = blend == .alpha_test },
                .label = "billboards",
            };
            desc.layout.attrs[shaders.attr_bb_center] = .{ .offset = @offsetOf(BillboardVertex, "center"), .format = .FLOAT3 };
            desc.layout.attrs[shaders.attr_bb_corner] = .{ .offset = @offsetOf(BillboardVertex, "corner"), .format = .FLOAT2 };
            desc.layout.attrs[shaders.attr_bb_uv] = .{ .offset = @offsetOf(BillboardVertex, "uv"), .format = .FLOAT2 };
            desc.layout.attrs[shaders.attr_bb_color] = .{ .offset = @offsetOf(BillboardVertex, "color"), .format = .FLOAT4 };
            desc.layout.buffers[0].stride = @sizeOf(BillboardVertex);
            switch (blend) {
                .additive => desc.colors[0].blend = .{ .enabled = true, .src_factor_rgb = .SRC_ALPHA, .dst_factor_rgb = .ONE, .src_factor_alpha = .ZERO, .dst_factor_alpha = .ONE },
                .alpha => desc.colors[0].blend = .{ .enabled = true, .src_factor_rgb = .SRC_ALPHA, .dst_factor_rgb = .ONE_MINUS_SRC_ALPHA },
                .alpha_test => {},
            }
            self.billboard_pipelines[@backingInt(blend)] = sg.makePipeline(desc);
        }

        const pt_shader = sg.makeShader(shaders.particleShader(backend));
        self.gpu_shaders[4] = pt_shader;
        for (std.enums.values(armada.sprites.Blend)) |blend| {
            var desc: sg.PipelineDesc = .{
                .shader = pt_shader,
                .depth = .{ .compare = .LESS_EQUAL, .write_enabled = false },
                .label = "particles",
            };
            desc.layout.attrs[shaders.attr_pt_start] = .{ .offset = @offsetOf(ParticleVertex, "start"), .format = .FLOAT3 };
            desc.layout.attrs[shaders.attr_pt_corner] = .{ .offset = @offsetOf(ParticleVertex, "corner"), .format = .FLOAT2 };
            desc.layout.attrs[shaders.attr_pt_uv] = .{ .offset = @offsetOf(ParticleVertex, "uv"), .format = .FLOAT2 };
            desc.layout.attrs[shaders.attr_pt_color] = .{ .offset = @offsetOf(ParticleVertex, "color"), .format = .FLOAT4 };
            desc.layout.attrs[shaders.attr_pt_velocity] = .{ .offset = @offsetOf(ParticleVertex, "velocity"), .format = .FLOAT3 };
            desc.layout.attrs[shaders.attr_pt_params] = .{ .offset = @offsetOf(ParticleVertex, "params"), .format = .FLOAT4 };
            desc.layout.buffers[0].stride = @sizeOf(ParticleVertex);
            desc.colors[0].blend = switch (blend) {
                .additive => .{ .enabled = true, .src_factor_rgb = .SRC_ALPHA, .dst_factor_rgb = .ONE, .src_factor_alpha = .ZERO, .dst_factor_alpha = .ONE },
                else => .{ .enabled = true, .src_factor_rgb = .SRC_ALPHA, .dst_factor_rgb = .ONE_MINUS_SRC_ALPHA },
            };
            self.particle_pipelines[@backingInt(blend)] = sg.makePipeline(desc);
        }

        const white_px = [4]u8{ 255, 255, 255, 255 };
        self.white = makeTexture(1, 1, 1, &white_px, "white");
        return self;
    }

    /// A textured quad between four world-space corners (see
    /// shaders.QuadVsParams for the order), additive.
    pub fn drawQuad(self: *Renderer, view_proj: math.Mat4, corners: [4]math.Vec3, tex: Texture, uv: [4]f32, tint: [4]f32) void {
        self.quad(self.quad_pipeline, self.sampler, view_proj, corners, tex.view, uv, tint);
    }

    /// The same, blended by the texture's alpha and without a depth test
    /// (the fog of war over the map).
    pub fn drawPlane(self: *Renderer, view_proj: math.Mat4, corners: [4]math.Vec3, view: sg.View, uv: [4]f32) void {
        self.quad(self.plane_pipeline, self.sky_sampler, view_proj, corners, view, uv, @splat(1));
    }

    fn quad(_: *Renderer, pipeline: sg.Pipeline, sampler: sg.Sampler, view_proj: math.Mat4, corners: [4]math.Vec3, view: sg.View, uv: [4]f32, tint: [4]f32) void {
        var vs: shaders.QuadVsParams = .{ .mvp = view_proj, .corners = undefined, .uv = uv };
        for (corners, &vs.corners) |c, *o| o.* = .{ c[0], c[1], c[2], 1 };
        const fs: shaders.QuadFsParams = .{ .tint = tint };
        sg.applyPipeline(pipeline);
        var bind: sg.Bindings = .{};
        bind.views[0] = view;
        bind.samplers[0] = sampler;
        sg.applyBindings(bind);
        sg.applyUniforms(0, sg.asRange(&vs));
        sg.applyUniforms(1, sg.asRange(&fs));
        sg.draw(0, 6, 1);
    }

    pub fn deinit(self: *Renderer) void {
        for (self.model_pipelines) |row| for (row) |p| sg.destroyPipeline(p);
        sg.destroyPipeline(self.line_pipeline);
        sg.destroyPipeline(self.sky_pipeline);
        for (self.billboard_pipelines) |p| sg.destroyPipeline(p);
        for (self.particle_pipelines) |p| sg.destroyPipeline(p);
        sg.destroyPipeline(self.quad_pipeline);
        sg.destroyPipeline(self.plane_pipeline);
        for (self.gpu_shaders) |sh| sg.destroyShader(sh);
        sg.destroySampler(self.sampler);
        sg.destroySampler(self.sky_sampler);
        var it = self.textures.iterator();
        while (it.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            if (e.value_ptr.image.id != self.white.image.id) destroyTexture(e.value_ptr.*);
        }
        self.textures.deinit(self.gpa);
        destroyTexture(self.white);
    }

    /// Texture view by model texture name; decoded on first use. Missing or
    /// broken textures fall back to white (and are counted).
    pub fn texture(self: *Renderer, io: Io, index: *const armada.textures.TextureIndex, name: []const u8) sg.View {
        return self.textureEntry(io, index, name).view;
    }

    pub fn textureEntry(self: *Renderer, io: Io, index: *const armada.textures.TextureIndex, name: []const u8) Texture {
        if (name.len == 0) return self.white;
        var buf: [256]u8 = undefined;
        if (name.len > buf.len) return self.white;
        const key = std.ascii.lowerString(buf[0..name.len], name);
        if (self.textures.get(key)) |t| return t;

        const tex = self.loadTexture(io, index, key) catch blk: {
            self.missing_textures += 1;
            break :blk self.white;
        };
        const owned = self.gpa.dupe(u8, key) catch return tex;
        self.textures.put(self.gpa, owned, tex) catch {
            self.gpa.free(owned);
        };
        return tex;
    }

    /// Builds a static buffer of camera-facing quads, batched by texture
    /// and blend mode.
    pub fn makeBillboards(
        self: *Renderer,
        io: Io,
        index: *const armada.textures.TextureIndex,
        instances: []BillboardInstance,
    ) !GpuBillboards {
        std.mem.sort(BillboardInstance, instances, {}, struct {
            fn lessThan(_: void, a: BillboardInstance, b: BillboardInstance) bool {
                if (a.group != b.group) return a.group < b.group;
                const o = std.ascii.orderIgnoreCase(a.sprite.texture, b.sprite.texture);
                if (o != .eq) return o == .lt;
                return @backingInt(a.sprite.blend) < @backingInt(b.sprite.blend);
            }
        }.lessThan);

        var verts: std.ArrayList(BillboardVertex) = .empty;
        defer verts.deinit(self.gpa);
        var batches: std.ArrayList(GpuBillboards.Batch) = .empty;
        errdefer batches.deinit(self.gpa);
        for (instances, 0..) |inst, i| {
            const new_batch = i == 0 or
                !std.ascii.eqlIgnoreCase(inst.sprite.texture, instances[i - 1].sprite.texture) or
                inst.sprite.blend != instances[i - 1].sprite.blend or
                inst.animation != instances[i - 1].animation or
                inst.group != instances[i - 1].group;
            const tex = self.textureEntry(io, index, inst.sprite.texture);
            if (new_batch) try batches.append(self.gpa, .{ .view = tex.view, .blend = inst.sprite.blend, .animation = inst.animation, .first = @intCast(verts.items.len), .count = 0, .group = inst.group });
            const uv = inst.sprite.uv(tex.width, tex.height);
            const hw = inst.size[0] / 2;
            const hh = inst.size[1] / 2;
            const corners = [_][4]f32{
                .{ -hw, -hh, uv[0], uv[3] }, .{ hw, -hh, uv[2], uv[3] }, .{ hw, hh, uv[2], uv[1] },
                .{ -hw, -hh, uv[0], uv[3] }, .{ hw, hh, uv[2], uv[1] },  .{ -hw, hh, uv[0], uv[1] },
            };
            for (corners) |c| try verts.append(self.gpa, .{ .center = inst.position, .corner = .{ c[0], c[1] }, .uv = .{ c[2], c[3] }, .color = inst.color });
            batches.items[batches.items.len - 1].count += 6;
        }
        return .{
            .buf = if (verts.items.len > 0) sg.makeBuffer(.{ .usage = .{ .vertex_buffer = true }, .data = sg.asRange(verts.items), .label = "billboards" }) else .{},
            .batches = try batches.toOwnedSlice(self.gpa),
        };
    }

    /// Expands emitters into stateless particles (one static buffer).
    /// Spray: one particle per firing period over the lifespan, in a cone
    /// of `spread_angle` around the direction. Cloud: `particle_count`
    /// particles within `cloud_radius`, drifting in random directions.
    /// Start size comes from the sprite node `sprite=` names (1 unit for
    /// plain sprites). Sprays with zero velocity (contrails) stay at the
    /// emitter: in the game the moving projectile draws the trail.
    pub fn makeParticles(
        self: *Renderer,
        io: Io,
        index: *const armada.textures.TextureIndex,
        library: *const armada.sprites.Library,
        emitters: []const ParticleEmitter,
    ) !GpuBillboards {
        const Item = struct { sprite: armada.sprites.Sprite, size: f32, tint: [3]f32, e: *const ParticleEmitter };
        var items: std.ArrayList(Item) = .empty;
        defer items.deinit(self.gpa);
        for (emitters) |*e| {
            if (e.def.kind == .other) continue;
            // `sprite=` names a sprite node (with size and colour) or a
            // plain sprite; fall back to the generic particle dot.
            const name = if (e.def.sprite.len > 0) e.def.sprite else "particle";
            var item: Item = .{ .sprite = undefined, .size = 1, .tint = .{ 1, 1, 1 }, .e = e };
            if (library.node(name)) |n| {
                item.sprite = library.sprite(n.sprite) orelse continue;
                item.size = @max(n.size[0], n.size[1]);
                item.tint = n.colour;
            } else {
                item.sprite = library.sprite(name) orelse library.sprite("particle") orelse continue;
            }
            try items.append(self.gpa, item);
        }
        std.mem.sort(Item, items.items, {}, struct {
            fn lessThan(_: void, a: Item, b: Item) bool {
                const o = std.ascii.orderIgnoreCase(a.sprite.texture, b.sprite.texture);
                if (o != .eq) return o == .lt;
                return @backingInt(a.sprite.blend) < @backingInt(b.sprite.blend);
            }
        }.lessThan);

        var verts: std.ArrayList(ParticleVertex) = .empty;
        defer verts.deinit(self.gpa);
        var batches: std.ArrayList(GpuBillboards.Batch) = .empty;
        errdefer batches.deinit(self.gpa);
        for (items.items, 0..) |it, i| {
            const tex = self.textureEntry(io, index, it.sprite.texture);
            if (i == 0 or !std.ascii.eqlIgnoreCase(it.sprite.texture, items.items[i - 1].sprite.texture) or it.sprite.blend != items.items[i - 1].sprite.blend)
                try batches.append(self.gpa, .{ .view = tex.view, .blend = it.sprite.blend, .animation = null, .first = @intCast(verts.items.len), .count = 0 });
            const uv = it.sprite.uv(tex.width, tex.height);
            const d = it.e.def;
            const sc = it.e.scale;
            const life = @max(d.lifespan, 0.05);
            var prng = std.Random.DefaultPrng.init(it.e.seed);
            const rng = prng.random();
            const count: u32 = switch (d.kind) {
                .spray => @intFromFloat(std.math.clamp(@ceil(life / @max(d.firing_period, 0.01)), 1, 64)),
                else => std.math.clamp(d.particle_count, 1, 128),
            };
            for (0..count) |k| {
                var start = it.e.position;
                var vel: math.Vec3 = undefined;
                var phase: f32 = undefined;
                if (d.kind == .spray) {
                    vel = math.scale(coneSample(rng, it.e.direction, std.math.degreesToRadians(d.spread_angle)), d.velocity * sc);
                    phase = @as(f32, @floatFromInt(k)) * @max(d.firing_period, 0.01);
                } else {
                    const off = math.scale(sphereSample(rng), d.cloud_radius * sc * @sqrt(rng.float(f32)));
                    start = math.add(start, off);
                    vel = math.scale(sphereSample(rng), d.velocity * sc);
                    phase = rng.float(f32) * life;
                }
                const params: [4]f32 = .{ phase, life, it.size * sc, d.expansion_rate * sc };
                const corners = [_][4]f32{
                    .{ -0.5, -0.5, uv[0], uv[3] }, .{ 0.5, -0.5, uv[2], uv[3] }, .{ 0.5, 0.5, uv[2], uv[1] },
                    .{ -0.5, -0.5, uv[0], uv[3] }, .{ 0.5, 0.5, uv[2], uv[1] },  .{ -0.5, 0.5, uv[0], uv[1] },
                };
                for (corners) |c| try verts.append(self.gpa, .{
                    .start = start,
                    .corner = .{ c[0], c[1] },
                    .uv = .{ c[2], c[3] },
                    .color = .{ d.colour[0] * it.tint[0], d.colour[1] * it.tint[1], d.colour[2] * it.tint[2], 1 },
                    .velocity = vel,
                    .params = params,
                });
                batches.items[batches.items.len - 1].count += 6;
            }
        }
        return .{
            .buf = if (verts.items.len > 0) sg.makeBuffer(.{ .usage = .{ .vertex_buffer = true }, .data = sg.asRange(verts.items), .label = "particles" }) else .{},
            .batches = try batches.toOwnedSlice(self.gpa),
        };
    }

    /// Particles draw after solid geometry (call in the additive phase).
    pub fn drawParticles(self: *Renderer, pt: *const GpuBillboards, view_proj: math.Mat4, view: math.Mat4, time: f32) void {
        if (pt.batches.len == 0 or sg.queryBufferState(pt.buf) != .VALID) return;
        const vs: shaders.ParticleVsParams = .{
            .mvp = view_proj,
            .right = .{ view[0], view[4], view[8], 0 },
            .up = .{ view[1], view[5], view[9], 0 },
            .time = .{ time, 0, 0, 0 },
        };
        for (pt.batches) |b| {
            sg.applyPipeline(self.particle_pipelines[@backingInt(b.blend)]);
            sg.applyUniforms(0, sg.asRange(&vs));
            var bind: sg.Bindings = .{};
            bind.vertex_buffers[0] = pt.buf;
            bind.views[0] = b.view;
            bind.samplers[0] = self.sampler;
            sg.applyBindings(bind);
            const fs: shaders.BillboardFsParams = .{ .params = .{ 0, 0, 0, 0 }, .tint = .{ 1, 1, 1, 0 } };
            sg.applyUniforms(1, sg.asRange(&fs));
            sg.draw(b.first, b.count, 1);
        }
    }

    /// Alpha-tested sprites draw in the solid phase, blended ones in the
    /// additive phase. `view` is the camera's view matrix; `time` (seconds)
    /// drives sprite animations.
    pub fn drawBillboards(self: *Renderer, bb: *const GpuBillboards, view_proj: math.Mat4, view: math.Mat4, phase: Phase, time: f32) void {
        self.drawBillboardsFaded(bb, view_proj, view, phase, time, &.{});
    }

    /// As `drawBillboards`; `fade[g]` (0..1) scales the brightness of
    /// group `g`'s sprites, which are skipped at 0. Groups outside `fade`
    /// draw at full brightness.
    pub fn drawBillboardsFaded(self: *Renderer, bb: *const GpuBillboards, view_proj: math.Mat4, view: math.Mat4, phase: Phase, time: f32, fade: []const f32) void {
        if (bb.batches.len == 0 or sg.queryBufferState(bb.buf) != .VALID) return;
        const vs: shaders.BillboardVsParams = .{
            .mvp = view_proj,
            .right = .{ view[0], view[4], view[8], 0 },
            .up = .{ view[1], view[5], view[9], 0 },
        };
        for (bb.batches) |b| {
            if ((b.blend == .alpha_test) != (phase == .solid)) continue;
            const anim: armada.sprites.Animation.State = if (b.animation) |an| an.evaluate(time) else .{};
            if (!anim.visible) continue;
            const bright: f32 = if (b.group > 0 and b.group < fade.len) fade[b.group] else 1;
            if (bright <= 0) continue;
            sg.applyPipeline(self.billboard_pipelines[@backingInt(b.blend)]);
            sg.applyUniforms(0, sg.asRange(&vs));
            var bind: sg.Bindings = .{};
            bind.vertex_buffers[0] = bb.buf;
            bind.views[0] = b.view;
            bind.samplers[0] = self.sampler;
            sg.applyBindings(bind);
            const fs: shaders.BillboardFsParams = .{
                .params = .{ if (b.blend == .alpha_test) 0.5 else 0, 1 - bright, 0, 0 },
                // A colour animation replaces the node's colour.
                .tint = .{ anim.tint[0], anim.tint[1], anim.tint[2], if (b.animation != null and b.animation.?.field == .colour) 1 else 0 },
            };
            sg.applyUniforms(1, sg.asRange(&fs));
            sg.draw(b.first, b.count, 1);
        }
    }

    fn loadTexture(self: *Renderer, io: Io, index: *const armada.textures.TextureIndex, name: []const u8) !Texture {
        var img = try index.load(self.gpa, io, name);
        defer img.deinit(self.gpa);
        const mips = try armada.textures.buildMipChain(self.gpa, img);
        defer self.gpa.free(mips.data);
        return makeTexture(img.width, img.height, mips.levels, mips.data, "sod-texture");
    }

    /// `library` resolves texture flipbooks (null: none).
    pub fn upload(
        self: *Renderer,
        io: Io,
        index: *const armada.textures.TextureIndex,
        library: ?*const armada.sprites.Library,
        m: *const model_fmt.Model,
    ) !GpuModel {
        // Effect models can be all emitters and sprites, with no meshes.
        if (m.vertices.len == 0) return .{ .vbuf = .{}, .ibuf = .{}, .batches = &.{}, .radius = m.radius(), .center = m.center(), .half_extent = halfExtent(m) };
        const batches = try self.gpa.alloc(GpuBatch, m.batches.len);
        for (batches, m.batches) |*gb, b| {
            gb.* = .{
                .view = self.texture(io, index, b.texture),
                .blend = b.blend,
                .cull = b.cull_backfaces,
                .ambient = b.ambient,
                .diffuse = b.diffuse,
                .unlit = b.unlit,
                .first = b.first_index,
                .count = b.index_count,
                .chain = b.chain,
                .team = b.team,
                .uv_animation = if (library) |lib| (if (b.uv_animation.len > 0) lib.animation(b.uv_animation) else null) else null,
                .atmosphere = b.atmosphere,
            };
        }
        return .{
            .vbuf = sg.makeBuffer(.{ .usage = .{ .vertex_buffer = true }, .data = sg.asRange(m.vertices), .label = "model-vertices" }),
            .ibuf = sg.makeBuffer(.{ .usage = .{ .index_buffer = true }, .data = sg.asRange(m.indices), .label = "model-indices" }),
            .batches = batches,
            .radius = m.radius(),
            .center = m.center(),
            .half_extent = halfExtent(m),
        };
    }

    /// `chain_matrices`: current matrices of the model's animation chains
    /// (empty for static drawing); animated batches use them.
    pub fn drawModel(
        self: *Renderer,
        gpu: *const GpuModel,
        view_proj: math.Mat4,
        model_matrix: math.Mat4,
        chain_matrices: []const math.Mat4,
        light: Light,
        phase: Phase,
    ) void {
        // A failed buffer creation (e.g. pool exhausted) must not abort.
        if (gpu.batches.len == 0 or sg.queryBufferState(gpu.vbuf) != .VALID or sg.queryBufferState(gpu.ibuf) != .VALID) return;
        const static_vs: shaders.ModelVsParams = .{ .mvp = math.mul(view_proj, model_matrix), .model = model_matrix };
        var current: ?sg.Pipeline = null;
        var current_chain: ?u16 = null;
        var current_flipbook = false;
        const see_through = light.opacity < 1;
        if ((light.ghost != null or see_through) and phase != .additive) return;
        for (gpu.batches) |b| {
            // Faces are counted in model (index buffer) order.
            var count = b.count;
            if (light.face_limit) |lim| {
                const shown: u64 = @as(u64, lim) * 3;
                count = if (shown <= b.first) 0 else @intCast(@min(shown - b.first, b.count));
                if (count == 0) continue;
            }
            // Blended batches (glow, atmospheres) draw after solid geometry.
            if (light.ghost == null and !see_through and (b.blend == .additive or b.blend == .alpha) != (phase == .additive)) continue;
            const chain: ?u16 = if (b.chain) |c| (if (c < chain_matrices.len) c else null) else null;
            const blend = if (light.ghost != null)
                model_fmt.Blend.additive
            else if (see_through and b.blend != .additive)
                model_fmt.Blend.alpha
            else
                b.blend;
            const pip = self.model_pipelines[@backingInt(blend)][@intFromBool(b.cull)];
            const new_pip = current == null or current.?.id != pip.id;
            if (new_pip) {
                sg.applyPipeline(pip);
                current = pip;
            }
            const flipbook = b.uv_animation != null or b.atmosphere;
            if (new_pip or chain != current_chain or flipbook or current_flipbook) {
                var vs = static_vs;
                if (chain) |c| {
                    const m = math.mul(model_matrix, chain_matrices[c]);
                    vs = .{ .mvp = math.mul(view_proj, m), .model = m };
                }
                if (b.uv_animation) |an| {
                    const o = an.uvOffset(light.time);
                    vs.uv_offset = .{ o[0], o[1], 0, 0 };
                }
                if (b.atmosphere) {
                    const m = math.mul(model_matrix, math.rotationY(light.atmosphere_yaw));
                    vs.mvp = math.mul(view_proj, m);
                    vs.model = m;
                    if (light.turbulence) |t| vs.uv_offset = .{ 0, 0, t, 1 };
                }
                sg.applyUniforms(0, sg.asRange(&vs));
                current_chain = chain;
                current_flipbook = flipbook;
            }
            var bind: sg.Bindings = .{};
            bind.vertex_buffers[0] = gpu.vbuf;
            bind.index_buffer = gpu.ibuf;
            bind.views[0] = b.view;
            bind.samplers[0] = self.sampler;
            sg.applyBindings(bind);
            var fs: shaders.ModelFsParams = if (light.ghost) |g| .{
                .light_dir = .{ light.direction[0], light.direction[1], light.direction[2], 0 },
                .ambient = .{ g[0], g[1], g[2], 1 },
                .diffuse = .{ g[0], g[1], g[2], 1 },
                .params = .{ 0, 1, 1, 0 },
            } else blk: {
                const at = light.atmosphere_tint;
                const mat_ambient: [3]f32 = if (b.atmosphere) .{ at[0] * 0.5, at[1] * 0.5, at[2] * 0.5 } else b.ambient;
                const mat_diffuse: [3]f32 = if (b.atmosphere) .{ at[0] * 0.75, at[1] * 0.75, at[2] * 0.75 } else b.diffuse;
                break :blk self.litParams(b, light, mat_ambient, mat_diffuse);
            };
            if (see_through) {
                fs.params[2] *= light.opacity;
                // Opaque parts fade evenly: their textures' alpha is a
                // mask for lights and glow (forbital's is nearly all 0),
                // not transparency.
                if (b.blend != .additive and b.blend != .alpha) fs.params[3] = 1;
            }
            sg.applyUniforms(1, sg.asRange(&fs));
            sg.draw(b.first, count, 1);
        }
    }

    fn litParams(self: *const Renderer, b: anytype, light: Light, mat_ambient: [3]f32, mat_diffuse: [3]f32) shaders.ModelFsParams {
        _ = self;
        return .{
            .light_dir = .{ light.direction[0], light.direction[1], light.direction[2], 0 },
            .ambient = .{ mat_ambient[0] * light.ambient[0], mat_ambient[1] * light.ambient[1], mat_ambient[2] * light.ambient[2], 1 },
            // Unlit parts (lighting model 0: glows, beams) take their
            // material's colour, or the team's, as is: "glow_orange",
            // the mining beam's blue "add_orebeam".
            .diffuse = if (b.unlit)
                (if (b.team) .{ light.team[0], light.team[1], light.team[2], 1 } else .{ mat_diffuse[0], mat_diffuse[1], mat_diffuse[2], 1 })
            else if (b.team)
                .{ light.team[0] * light.diffuse[0], light.team[1] * light.diffuse[1], light.team[2] * light.diffuse[2], 1 }
            else
                .{ mat_diffuse[0] * light.diffuse[0], mat_diffuse[1] * light.diffuse[1], mat_diffuse[2] * light.diffuse[2], 1 },
            .params = .{ if (b.blend == .alpha_test) 0.5 else 0, if (b.unlit) 1 else 0, 1, 0 },
            .light2_dir = .{ light.direction2[0], light.direction2[1], light.direction2[2], 0 },
            .diffuse2 = if (b.team)
                .{ light.team[0] * light.diffuse2[0], light.team[1] * light.diffuse2[1], light.team[2] * light.diffuse2[2], 1 }
            else
                .{ mat_diffuse[0] * light.diffuse2[0], mat_diffuse[1] * light.diffuse2[1], mat_diffuse[2] * light.diffuse2[2], 1 },
            .light3_dir = .{ light.direction3[0], light.direction3[1], light.direction3[2], 0 },
            .diffuse3 = if (b.team)
                .{ light.team[0] * light.diffuse3[0], light.team[1] * light.diffuse3[1], light.team[2] * light.diffuse3[2], 1 }
            else
                .{ mat_diffuse[0] * light.diffuse3[0], mat_diffuse[1] * light.diffuse3[1], mat_diffuse[2] * light.diffuse3[2], 1 },
            .light4_dir = .{ light.direction4[0], light.direction4[1], light.direction4[2], 0 },
            .diffuse4 = if (b.team)
                .{ light.team[0] * light.diffuse4[0], light.team[1] * light.diffuse4[1], light.team[2] * light.diffuse4[2], 1 }
            else
                .{ mat_diffuse[0] * light.diffuse4[0], mat_diffuse[1] * light.diffuse4[1], mat_diffuse[2] * light.diffuse4[2], 1 },
        };
    }

    /// Draws a background box unlit, behind everything. Call first in the
    /// pass with a rotation-only view (camera at the origin).
    pub fn drawSky(self: *Renderer, gpu: *const GpuModel, view_proj: math.Mat4, model_matrix: math.Mat4) void {
        sg.applyPipeline(self.sky_pipeline);
        const vs: shaders.ModelVsParams = .{ .mvp = math.mul(view_proj, model_matrix), .model = model_matrix };
        sg.applyUniforms(0, sg.asRange(&vs));
        for (gpu.batches) |b| {
            var bind: sg.Bindings = .{};
            bind.vertex_buffers[0] = gpu.vbuf;
            bind.index_buffer = gpu.ibuf;
            bind.views[0] = b.view;
            bind.samplers[0] = self.sky_sampler;
            sg.applyBindings(bind);
            // Unlit parts take their colour from `diffuse`: white shows the
            // picture as it is (black would leave the sky black).
            const fs: shaders.ModelFsParams = .{ .light_dir = @splat(0), .ambient = @splat(1), .diffuse = @splat(1), .params = .{ 0, 1, 1, 0 } };
            sg.applyUniforms(1, sg.asRange(&fs));
            sg.draw(b.first, b.count, 1);
        }
    }

    pub fn makeLines(vertices: []const LineVertex) Lines {
        if (vertices.len == 0) return .{ .buf = .{}, .count = 0 };
        return .{
            .buf = sg.makeBuffer(.{ .usage = .{ .vertex_buffer = true }, .data = sg.asRange(vertices), .label = "lines" }),
            .count = @intCast(vertices.len),
        };
    }

    pub fn drawLines(self: *Renderer, lines: *const Lines, mvp: math.Mat4) void {
        if (lines.count == 0) return;
        sg.applyPipeline(self.line_pipeline);
        var bind: sg.Bindings = .{};
        bind.vertex_buffers[0] = lines.buf;
        sg.applyBindings(bind);
        const vs: shaders.LineVsParams = .{ .mvp = mvp };
        sg.applyUniforms(0, sg.asRange(&vs));
        sg.draw(0, lines.count, 1);
    }

    pub fn projection(self: *const Renderer, fovy: f32, aspect: f32, near: f32, far: f32) math.Mat4 {
        return math.perspective(fovy, aspect, near, far, self.zero_to_one_depth);
    }
};

fn makeTexture(width: u32, height: u32, levels: u32, data: []const u8, label: [*:0]const u8) Texture {
    const image = sg.makeImage(.{
        .width = @intCast(width),
        .height = @intCast(height),
        .num_mipmaps = @intCast(levels),
        .pixel_format = .RGBA8,
        .data = .{ .ptr = data.ptr, .size = data.len },
        .label = label,
    });
    return .{
        .image = image,
        .view = sg.makeView(.{ .texture = .{ .image = image } }),
        .width = @floatFromInt(width),
        .height = @floatFromInt(height),
    };
}

fn destroyTexture(t: Texture) void {
    sg.destroyView(t.view);
    sg.destroyImage(t.image);
}

/// Adds a small 3-axis cross at `p` to `out` (hardpoint markers).
pub fn appendCross(gpa: Allocator, out: *std.ArrayList(LineVertex), p: math.Vec3, size: f32, color: [4]f32) !void {
    for (0..3) |axis| {
        var a = p;
        var b = p;
        a[axis] -= size;
        b[axis] += size;
        try out.append(gpa, .{ .position = a, .color = color });
        try out.append(gpa, .{ .position = b, .color = color });
    }
}

/// A square grid on the XZ plane centred on the origin.
pub fn appendGrid(gpa: Allocator, out: *std.ArrayList(LineVertex), half_size: f32, step: f32, y: f32, color: [4]f32) !void {
    var x: f32 = -half_size;
    while (x <= half_size + 0.001) : (x += step) {
        try out.append(gpa, .{ .position = .{ x, y, -half_size }, .color = color });
        try out.append(gpa, .{ .position = .{ x, y, half_size }, .color = color });
        try out.append(gpa, .{ .position = .{ -half_size, y, x }, .color = color });
        try out.append(gpa, .{ .position = .{ half_size, y, x }, .color = color });
    }
}

fn sphereSample(rng: std.Random) math.Vec3 {
    const z = rng.float(f32) * 2 - 1;
    const a = rng.float(f32) * std.math.tau;
    const r = @sqrt(1 - z * z);
    return .{ r * @cos(a), z, r * @sin(a) };
}

/// Random unit vector within `half_angle` of `dir`.
fn coneSample(rng: std.Random, dir: math.Vec3, half_angle: f32) math.Vec3 {
    const cos_max = @cos(half_angle);
    const z = 1 - rng.float(f32) * (1 - cos_max);
    const a = rng.float(f32) * std.math.tau;
    const r = @sqrt(@max(0, 1 - z * z));
    const helper: math.Vec3 = if (@abs(dir[1]) < 0.9) .{ 0, 1, 0 } else .{ 1, 0, 0 };
    const u = math.normalize(math.cross(dir, helper));
    const v = math.cross(dir, u);
    return math.add(math.add(math.scale(u, r * @cos(a)), math.scale(v, r * @sin(a))), math.scale(dir, z));
}

fn halfExtent(m: *const model_fmt.Model) math.Vec3 {
    var h: math.Vec3 = undefined;
    for (0..3) |i| h[i] = @max(m.bounds_max[i] - m.bounds_min[i], 0) / 2;
    return h;
}
