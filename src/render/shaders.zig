//! Shaders for the model and line pipelines, written by hand for each
//! sokol backend: HLSL 5 (Direct3D 11, Windows), GLSL 4.30 (OpenGL,
//! Linux/Windows) and MSL (Metal, macOS).
//!
//! Uniform layouts must match `ModelVsParams`, `ModelFsParams` and
//! `LineVsParams`. Matrices are column-major float[16]; HLSL reads them as
//! `row_major`, i.e. transposed, so `mul(v, M)` computes `M * v`.
//! GLSL receives uniform blocks as vec4 arrays (sokol's GL convention).

const sg = @import("sokol").gfx;

pub const ModelVsParams = extern struct {
    mvp: [16]f32,
    model: [16]f32,
    /// xy: texture-coordinate offset (flipbook animations); z: time and
    /// w > 0.5: planet-atmosphere turbulence (GroundMesh::mAddTurbulence),
    /// u += 0.01 sin(3θ + 7φ + t), v += 0.01 sin(1.5θ + 5φ + 0.6t) from
    /// the vertex's polar angle θ and longitude φ (Storm3D axes).
    uv_offset: [4]f32 = .{ 0, 0, 0, 0 },
};

pub const ModelFsParams = extern struct {
    /// xyz: unit direction towards the light, world space.
    light_dir: [4]f32,
    ambient: [4]f32,
    diffuse: [4]f32,
    /// x: alpha-test threshold (0 = off), y: 1 = unlit (coloured by
    /// `diffuse` alone), z: alpha scale.
    params: [4]f32,
    /// A second directional light (maps light ships from above and
    /// below); zero colour when unused.
    light2_dir: [4]f32 = @splat(0),
    diffuse2: [4]f32 = @splat(0),
    /// A third (some maps have three).
    light3_dir: [4]f32 = @splat(0),
    diffuse3: [4]f32 = @splat(0),
    /// A fourth: nearby nebulae's glow (their point lights, folded into
    /// one direction on the CPU); zero colour when none.
    light4_dir: [4]f32 = @splat(0),
    diffuse4: [4]f32 = @splat(0),
};

pub const LineVsParams = extern struct {
    mvp: [16]f32,
};

// Vertex attribute slots.
pub const attr_position = 0;
pub const attr_normal = 1;
pub const attr_texcoord = 2;
pub const attr_color = 1;

pub fn modelShader(backend: sg.Backend) sg.ShaderDesc {
    var desc: sg.ShaderDesc = .{ .label = "model" };
    desc.attrs[attr_position] = .{ .base_type = .FLOAT, .glsl_name = "position", .hlsl_sem_name = "TEXCOORD", .hlsl_sem_index = 0 };
    desc.attrs[attr_normal] = .{ .base_type = .FLOAT, .glsl_name = "normal", .hlsl_sem_name = "TEXCOORD", .hlsl_sem_index = 1 };
    desc.attrs[attr_texcoord] = .{ .base_type = .FLOAT, .glsl_name = "texcoord", .hlsl_sem_name = "TEXCOORD", .hlsl_sem_index = 2 };

    desc.uniform_blocks[0] = .{ .stage = .VERTEX, .size = @sizeOf(ModelVsParams), .hlsl_register_b_n = 0, .msl_buffer_n = 0 };
    desc.uniform_blocks[0].glsl_uniforms[0] = .{ .type = .FLOAT4, .array_count = 9, .glsl_name = "vs_params" };
    desc.uniform_blocks[1] = .{ .stage = .FRAGMENT, .size = @sizeOf(ModelFsParams), .hlsl_register_b_n = 0, .msl_buffer_n = 0 };
    desc.uniform_blocks[1].glsl_uniforms[0] = .{ .type = .FLOAT4, .array_count = 10, .glsl_name = "fs_params" };

    desc.views[0] = .{ .texture = .{ .stage = .FRAGMENT, .image_type = ._2D, .sample_type = .FLOAT, .hlsl_register_t_n = 0, .msl_texture_n = 0 } };
    desc.samplers[0] = .{ .stage = .FRAGMENT, .sampler_type = .FILTERING, .hlsl_register_s_n = 0, .msl_sampler_n = 0 };
    desc.texture_sampler_pairs[0] = .{ .stage = .FRAGMENT, .view_slot = 0, .sampler_slot = 0, .glsl_name = "tex_smp" };

    switch (backend) {
        .D3D11 => {
            desc.vertex_func = .{ .source = model_vs_hlsl, .entry = "main", .d3d11_target = "vs_5_0" };
            desc.fragment_func = .{ .source = model_fs_hlsl, .entry = "main", .d3d11_target = "ps_5_0" };
        },
        .METAL_MACOS, .METAL_IOS, .METAL_SIMULATOR => {
            desc.vertex_func = .{ .source = model_vs_msl, .entry = "main0" };
            desc.fragment_func = .{ .source = model_fs_msl, .entry = "main0" };
        },
        else => {
            desc.vertex_func = .{ .source = model_vs_glsl };
            desc.fragment_func = .{ .source = model_fs_glsl };
        },
    }
    return desc;
}

pub fn lineShader(backend: sg.Backend) sg.ShaderDesc {
    var desc: sg.ShaderDesc = .{ .label = "line" };
    desc.attrs[attr_position] = .{ .base_type = .FLOAT, .glsl_name = "position", .hlsl_sem_name = "TEXCOORD", .hlsl_sem_index = 0 };
    desc.attrs[attr_color] = .{ .base_type = .FLOAT, .glsl_name = "color0", .hlsl_sem_name = "TEXCOORD", .hlsl_sem_index = 1 };
    desc.uniform_blocks[0] = .{ .stage = .VERTEX, .size = @sizeOf(LineVsParams), .hlsl_register_b_n = 0, .msl_buffer_n = 0 };
    desc.uniform_blocks[0].glsl_uniforms[0] = .{ .type = .FLOAT4, .array_count = 4, .glsl_name = "vs_params" };
    switch (backend) {
        .D3D11 => {
            desc.vertex_func = .{ .source = line_vs_hlsl, .entry = "main", .d3d11_target = "vs_5_0" };
            desc.fragment_func = .{ .source = line_fs_hlsl, .entry = "main", .d3d11_target = "ps_5_0" };
        },
        .METAL_MACOS, .METAL_IOS, .METAL_SIMULATOR => {
            desc.vertex_func = .{ .source = line_vs_msl, .entry = "main0" };
            desc.fragment_func = .{ .source = line_fs_msl, .entry = "main0" };
        },
        else => {
            desc.vertex_func = .{ .source = line_vs_glsl };
            desc.fragment_func = .{ .source = line_fs_glsl };
        },
    }
    return desc;
}

// ---------------------------------------------------------------- model

const model_vs_hlsl =
    \\cbuffer vs_params : register(b0) {
    \\    row_major float4x4 mvp;
    \\    row_major float4x4 model;
    \\    float4 uv_offset;
    \\};
    \\struct vs_in {
    \\    float3 position : TEXCOORD0;
    \\    float3 normal : TEXCOORD1;
    \\    float2 texcoord : TEXCOORD2;
    \\};
    \\struct vs_out {
    \\    float3 normal : TEXCOORD0;
    \\    float2 uv : TEXCOORD1;
    \\    float4 pos : SV_Position;
    \\};
    \\vs_out main(vs_in i) {
    \\    vs_out o;
    \\    o.pos = mul(float4(i.position, 1.0), mvp);
    \\    o.normal = mul(float4(i.normal, 0.0), model).xyz;
    \\    o.uv = i.texcoord + uv_offset.xy;
    \\    if (uv_offset.w > 0.5) {
    \\        float3 n = normalize(i.normal);
    \\        float th = acos(clamp(n.y, -1.0, 1.0));
    \\        float ph = atan2(n.x, -n.z);
    \\        o.uv.x += 0.01 * sin(3.0 * th + 7.0 * ph + uv_offset.z);
    \\        o.uv.y += 0.01 * sin(1.5 * th + 5.0 * ph + 0.6 * uv_offset.z);
    \\    }
    \\    return o;
    \\}
;

const model_fs_hlsl =
    \\cbuffer fs_params : register(b0) {
    \\    float4 light_dir;
    \\    float4 ambient;
    \\    float4 diffuse;
    \\    float4 params;
    \\    float4 light2_dir;
    \\    float4 diffuse2;
    \\    float4 light3_dir;
    \\    float4 diffuse3;
    \\    float4 light4_dir;
    \\    float4 diffuse4;
    \\};
    \\Texture2D<float4> tex : register(t0);
    \\SamplerState smp : register(s0);
    \\struct ps_in {
    \\    float3 normal : TEXCOORD0;
    \\    float2 uv : TEXCOORD1;
    \\};
    \\float4 main(ps_in i) : SV_Target0 {
    \\    float4 c = tex.Sample(smp, i.uv);
    \\    if (params.x > 0.0 && c.a < params.x) discard;
    \\    float3 n = normalize(i.normal);
    \\    float lambert = max(dot(n, light_dir.xyz), 0.0);
    \\    float lambert2 = max(dot(n, light2_dir.xyz), 0.0);
    \\    float lambert3 = max(dot(n, light3_dir.xyz), 0.0);
    \\    float lambert4 = max(dot(n, light4_dir.xyz), 0.0);
    \\    float3 light = params.y > 0.5 ? diffuse.rgb : ambient.rgb + diffuse.rgb * lambert + diffuse2.rgb * lambert2 + diffuse3.rgb * lambert3 + diffuse4.rgb * lambert4;
    \\    return float4(c.rgb * light, lerp(c.a, 1.0, params.w) * params.z);
    \\}
;

const model_vs_glsl =
    \\#version 430
    \\uniform vec4 vs_params[9];
    \\layout(location = 0) in vec3 position;
    \\layout(location = 1) in vec3 normal;
    \\layout(location = 2) in vec2 texcoord;
    \\layout(location = 0) out vec3 v_normal;
    \\layout(location = 1) out vec2 v_uv;
    \\void main() {
    \\    mat4 mvp = mat4(vs_params[0], vs_params[1], vs_params[2], vs_params[3]);
    \\    mat4 model = mat4(vs_params[4], vs_params[5], vs_params[6], vs_params[7]);
    \\    gl_Position = mvp * vec4(position, 1.0);
    \\    v_normal = (model * vec4(normal, 0.0)).xyz;
    \\    v_uv = texcoord + vs_params[8].xy;
    \\    if (vs_params[8].w > 0.5) {
    \\        vec3 n = normalize(normal);
    \\        float th = acos(clamp(n.y, -1.0, 1.0));
    \\        float ph = atan(n.x, -n.z);
    \\        v_uv.x += 0.01 * sin(3.0 * th + 7.0 * ph + vs_params[8].z);
    \\        v_uv.y += 0.01 * sin(1.5 * th + 5.0 * ph + 0.6 * vs_params[8].z);
    \\    }
    \\}
;

const model_fs_glsl =
    \\#version 430
    \\uniform vec4 fs_params[10];
    \\uniform sampler2D tex_smp;
    \\layout(location = 0) in vec3 v_normal;
    \\layout(location = 1) in vec2 v_uv;
    \\layout(location = 0) out vec4 frag_color;
    \\void main() {
    \\    vec4 c = texture(tex_smp, v_uv);
    \\    if (fs_params[3].x > 0.0 && c.a < fs_params[3].x) discard;
    \\    vec3 n = normalize(v_normal);
    \\    float lambert = max(dot(n, fs_params[0].xyz), 0.0);
    \\    float lambert2 = max(dot(n, fs_params[4].xyz), 0.0);
    \\    float lambert3 = max(dot(n, fs_params[6].xyz), 0.0);
    \\    float lambert4 = max(dot(n, fs_params[8].xyz), 0.0);
    \\    vec3 light = fs_params[3].y > 0.5 ? fs_params[2].rgb : fs_params[1].rgb + fs_params[2].rgb * lambert + fs_params[5].rgb * lambert2 + fs_params[7].rgb * lambert3 + fs_params[9].rgb * lambert4;
    \\    frag_color = vec4(c.rgb * light, mix(c.a, 1.0, fs_params[3].w) * fs_params[3].z);
    \\}
;

const model_vs_msl =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\struct vs_params { float4x4 mvp; float4x4 model; float4 uv_offset; };
    \\struct vs_in {
    \\    float3 position [[attribute(0)]];
    \\    float3 normal [[attribute(1)]];
    \\    float2 texcoord [[attribute(2)]];
    \\};
    \\struct vs_out {
    \\    float4 pos [[position]];
    \\    float3 normal;
    \\    float2 uv;
    \\};
    \\vertex vs_out main0(vs_in in [[stage_in]], constant vs_params& p [[buffer(0)]]) {
    \\    vs_out o;
    \\    o.pos = p.mvp * float4(in.position, 1.0);
    \\    o.normal = (p.model * float4(in.normal, 0.0)).xyz;
    \\    o.uv = in.texcoord + p.uv_offset.xy;
    \\    if (p.uv_offset.w > 0.5) {
    \\        float3 n = normalize(in.normal);
    \\        float th = acos(clamp(n.y, -1.0, 1.0));
    \\        float ph = atan2(n.x, -n.z);
    \\        o.uv.x += 0.01 * sin(3.0 * th + 7.0 * ph + p.uv_offset.z);
    \\        o.uv.y += 0.01 * sin(1.5 * th + 5.0 * ph + 0.6 * p.uv_offset.z);
    \\    }
    \\    return o;
    \\}
;

const model_fs_msl =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\struct fs_params { float4 light_dir; float4 ambient; float4 diffuse; float4 params; float4 light2_dir; float4 diffuse2; float4 light3_dir; float4 diffuse3; float4 light4_dir; float4 diffuse4; };
    \\struct fs_in { float3 normal; float2 uv; };
    \\fragment float4 main0(fs_in in [[stage_in]], constant fs_params& p [[buffer(0)]],
    \\                      texture2d<float> tex [[texture(0)]], sampler smp [[sampler(0)]]) {
    \\    float4 c = tex.sample(smp, in.uv);
    \\    if (p.params.x > 0.0 && c.a < p.params.x) discard_fragment();
    \\    float3 n = normalize(in.normal);
    \\    float lambert = max(dot(n, p.light_dir.xyz), 0.0);
    \\    float lambert2 = max(dot(n, p.light2_dir.xyz), 0.0);
    \\    float lambert3 = max(dot(n, p.light3_dir.xyz), 0.0);
    \\    float lambert4 = max(dot(n, p.light4_dir.xyz), 0.0);
    \\    float3 light = p.params.y > 0.5 ? p.diffuse.rgb : p.ambient.rgb + p.diffuse.rgb * lambert + p.diffuse2.rgb * lambert2 + p.diffuse3.rgb * lambert3 + p.diffuse4.rgb * lambert4;
    \\    return float4(c.rgb * light, mix(c.a, 1.0, p.params.w) * p.params.z);
    \\}
;

// ---------------------------------------------------------------- lines

const line_vs_hlsl =
    \\cbuffer vs_params : register(b0) {
    \\    row_major float4x4 mvp;
    \\};
    \\struct vs_in {
    \\    float3 position : TEXCOORD0;
    \\    float4 color : TEXCOORD1;
    \\};
    \\struct vs_out {
    \\    float4 color : TEXCOORD0;
    \\    float4 pos : SV_Position;
    \\};
    \\vs_out main(vs_in i) {
    \\    vs_out o;
    \\    o.pos = mul(float4(i.position, 1.0), mvp);
    \\    o.color = i.color;
    \\    return o;
    \\}
;

const line_fs_hlsl =
    \\float4 main(float4 color : TEXCOORD0) : SV_Target0 {
    \\    return color;
    \\}
;

const line_vs_glsl =
    \\#version 430
    \\uniform vec4 vs_params[4];
    \\layout(location = 0) in vec3 position;
    \\layout(location = 1) in vec4 color0;
    \\layout(location = 0) out vec4 v_color;
    \\void main() {
    \\    mat4 mvp = mat4(vs_params[0], vs_params[1], vs_params[2], vs_params[3]);
    \\    gl_Position = mvp * vec4(position, 1.0);
    \\    v_color = color0;
    \\}
;

const line_fs_glsl =
    \\#version 430
    \\layout(location = 0) in vec4 v_color;
    \\layout(location = 0) out vec4 frag_color;
    \\void main() {
    \\    frag_color = v_color;
    \\}
;

const line_vs_msl =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\struct vs_params { float4x4 mvp; };
    \\struct vs_in { float3 position [[attribute(0)]]; float4 color [[attribute(1)]]; };
    \\struct vs_out { float4 pos [[position]]; float4 color; };
    \\vertex vs_out main0(vs_in in [[stage_in]], constant vs_params& p [[buffer(0)]]) {
    \\    vs_out o;
    \\    o.pos = p.mvp * float4(in.position, 1.0);
    \\    o.color = in.color;
    \\    return o;
    \\}
;

const line_fs_msl =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\struct fs_in { float4 color; };
    \\fragment float4 main0(fs_in in [[stage_in]]) {
    \\    return in.color;
    \\}
;

// ------------------------------------------------------------ billboards

/// Camera-facing quads: each vertex carries its quad's centre and its
/// corner offset in world units; the vertex shader expands along the
/// camera's right/up axes, so billboard buffers are static.
pub const BillboardVsParams = extern struct {
    mvp: [16]f32,
    right: [4]f32,
    up: [4]f32,
};

pub const BillboardFsParams = extern struct {
    /// x: alpha-test threshold (0 = off); y: fade (0 = full brightness,
    /// 1 = invisible).
    params: [4]f32,
    /// RGB from the batch's colour animation; w = 1 makes it replace the
    /// vertex colour (as a Storm3D colour channel overwrites a sprite
    /// node's colour), w = 0 leaves the vertex colour.
    tint: [4]f32,
};

pub const attr_bb_center = 0;
pub const attr_bb_corner = 1;
pub const attr_bb_uv = 2;
pub const attr_bb_color = 3;

pub fn billboardShader(backend: sg.Backend) sg.ShaderDesc {
    var desc: sg.ShaderDesc = .{ .label = "billboard" };
    const names = [_][*:0]const u8{ "center", "corner", "texcoord", "color0" };
    for (names, 0..) |n, i| desc.attrs[i] = .{ .base_type = .FLOAT, .glsl_name = n, .hlsl_sem_name = "TEXCOORD", .hlsl_sem_index = @intCast(i) };
    desc.uniform_blocks[0] = .{ .stage = .VERTEX, .size = @sizeOf(BillboardVsParams), .hlsl_register_b_n = 0, .msl_buffer_n = 0 };
    desc.uniform_blocks[0].glsl_uniforms[0] = .{ .type = .FLOAT4, .array_count = 6, .glsl_name = "vs_params" };
    desc.uniform_blocks[1] = .{ .stage = .FRAGMENT, .size = @sizeOf(BillboardFsParams), .hlsl_register_b_n = 0, .msl_buffer_n = 0 };
    desc.uniform_blocks[1].glsl_uniforms[0] = .{ .type = .FLOAT4, .array_count = 2, .glsl_name = "fs_params" };
    desc.views[0] = .{ .texture = .{ .stage = .FRAGMENT, .image_type = ._2D, .sample_type = .FLOAT, .hlsl_register_t_n = 0, .msl_texture_n = 0 } };
    desc.samplers[0] = .{ .stage = .FRAGMENT, .sampler_type = .FILTERING, .hlsl_register_s_n = 0, .msl_sampler_n = 0 };
    desc.texture_sampler_pairs[0] = .{ .stage = .FRAGMENT, .view_slot = 0, .sampler_slot = 0, .glsl_name = "tex_smp" };
    switch (backend) {
        .D3D11 => {
            desc.vertex_func = .{ .source = bb_vs_hlsl, .entry = "main", .d3d11_target = "vs_5_0" };
            desc.fragment_func = .{ .source = bb_fs_hlsl, .entry = "main", .d3d11_target = "ps_5_0" };
        },
        .METAL_MACOS, .METAL_IOS, .METAL_SIMULATOR => {
            desc.vertex_func = .{ .source = bb_vs_msl, .entry = "main0" };
            desc.fragment_func = .{ .source = bb_fs_msl, .entry = "main0" };
        },
        else => {
            desc.vertex_func = .{ .source = bb_vs_glsl };
            desc.fragment_func = .{ .source = bb_fs_glsl };
        },
    }
    return desc;
}

const bb_vs_hlsl =
    \\cbuffer vs_params : register(b0) {
    \\    row_major float4x4 mvp;
    \\    float4 right;
    \\    float4 up;
    \\};
    \\struct vs_in {
    \\    float3 center : TEXCOORD0;
    \\    float2 corner : TEXCOORD1;
    \\    float2 uv : TEXCOORD2;
    \\    float4 color : TEXCOORD3;
    \\};
    \\struct vs_out {
    \\    float2 uv : TEXCOORD0;
    \\    float4 color : TEXCOORD1;
    \\    float4 pos : SV_Position;
    \\};
    \\vs_out main(vs_in i) {
    \\    vs_out o;
    \\    float3 p = i.center + right.xyz * i.corner.x + up.xyz * i.corner.y;
    \\    o.pos = mul(float4(p, 1.0), mvp);
    \\    o.uv = i.uv;
    \\    o.color = i.color;
    \\    return o;
    \\}
;

const bb_fs_hlsl =
    \\cbuffer fs_params : register(b0) { float4 params; float4 tint; };
    \\Texture2D<float4> tex : register(t0);
    \\SamplerState smp : register(s0);
    \\struct ps_in { float2 uv : TEXCOORD0; float4 color : TEXCOORD1; };
    \\float4 main(ps_in i) : SV_Target0 {
    \\    float4 col = float4(lerp(i.color.rgb, tint.rgb, tint.w), i.color.a);
    \\    float4 c = tex.Sample(smp, i.uv) * col;
    \\    if (params.x > 0.0 && c.a < params.x) discard;
    \\    return c * (1.0 - params.y);
    \\}
;

const bb_vs_glsl =
    \\#version 430
    \\uniform vec4 vs_params[6];
    \\layout(location = 0) in vec3 center;
    \\layout(location = 1) in vec2 corner;
    \\layout(location = 2) in vec2 texcoord;
    \\layout(location = 3) in vec4 color0;
    \\layout(location = 0) out vec2 v_uv;
    \\layout(location = 1) out vec4 v_color;
    \\void main() {
    \\    mat4 mvp = mat4(vs_params[0], vs_params[1], vs_params[2], vs_params[3]);
    \\    vec3 p = center + vs_params[4].xyz * corner.x + vs_params[5].xyz * corner.y;
    \\    gl_Position = mvp * vec4(p, 1.0);
    \\    v_uv = texcoord;
    \\    v_color = color0;
    \\}
;

const bb_fs_glsl =
    \\#version 430
    \\uniform vec4 fs_params[1];
    \\uniform sampler2D tex_smp;
    \\layout(location = 0) in vec2 v_uv;
    \\layout(location = 1) in vec4 v_color;
    \\layout(location = 0) out vec4 frag_color;
    \\void main() {
    \\    vec4 col = vec4(mix(v_color.rgb, fs_params[1].rgb, fs_params[1].w), v_color.a);
    \\    vec4 c = texture(tex_smp, v_uv) * col;
    \\    if (fs_params[0].x > 0.0 && c.a < fs_params[0].x) discard;
    \\    frag_color = c * (1.0 - fs_params[0].y);
    \\}
;

const bb_vs_msl =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\struct vs_params { float4x4 mvp; float4 right; float4 up; };
    \\struct vs_in {
    \\    float3 center [[attribute(0)]];
    \\    float2 corner [[attribute(1)]];
    \\    float2 uv [[attribute(2)]];
    \\    float4 color [[attribute(3)]];
    \\};
    \\struct vs_out { float4 pos [[position]]; float2 uv; float4 color; };
    \\vertex vs_out main0(vs_in in [[stage_in]], constant vs_params& p [[buffer(0)]]) {
    \\    vs_out o;
    \\    float3 q = in.center + p.right.xyz * in.corner.x + p.up.xyz * in.corner.y;
    \\    o.pos = p.mvp * float4(q, 1.0);
    \\    o.uv = in.uv;
    \\    o.color = in.color;
    \\    return o;
    \\}
;

const bb_fs_msl =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\struct fs_params { float4 params; float4 tint; };
    \\struct fs_in { float2 uv; float4 color; };
    \\fragment float4 main0(fs_in in [[stage_in]], constant fs_params& p [[buffer(0)]],
    \\                      texture2d<float> tex [[texture(0)]], sampler smp [[sampler(0)]]) {
    \\    float4 col = float4(mix(in.color.rgb, p.tint.rgb, p.tint.w), in.color.a);
    \\    float4 c = tex.sample(smp, in.uv) * col;
    \\    if (p.params.x > 0.0 && c.a < p.params.x) discard_fragment();
    \\    return c * (1.0 - p.params.y);
    \\}
;

// ------------------------------------------------------------- particles

/// Stateless particles: each vertex carries its particle's emitter-relative
/// start, velocity and timing; the vertex shader computes age, position,
/// size and fade from `time`, so particle buffers are static. The fragment
/// stage is the billboard one.
pub const ParticleVsParams = extern struct {
    mvp: [16]f32,
    right: [4]f32,
    up: [4]f32,
    /// x: time in seconds.
    time: [4]f32,
};

pub const attr_pt_start = 0;
pub const attr_pt_corner = 1;
pub const attr_pt_uv = 2;
pub const attr_pt_color = 3;
pub const attr_pt_velocity = 4;
/// x: phase (s), y: lifespan (s), z: start size, w: growth per second.
pub const attr_pt_params = 5;

pub fn particleShader(backend: sg.Backend) sg.ShaderDesc {
    var desc = billboardShader(backend);
    desc.label = "particles";
    const names = [_][*:0]const u8{ "start", "corner", "texcoord", "color0", "velocity", "pparams" };
    for (names, 0..) |n, i| desc.attrs[i] = .{ .base_type = .FLOAT, .glsl_name = n, .hlsl_sem_name = "TEXCOORD", .hlsl_sem_index = @intCast(i) };
    desc.uniform_blocks[0] = .{ .stage = .VERTEX, .size = @sizeOf(ParticleVsParams), .hlsl_register_b_n = 0, .msl_buffer_n = 0 };
    desc.uniform_blocks[0].glsl_uniforms[0] = .{ .type = .FLOAT4, .array_count = 7, .glsl_name = "vs_params" };
    switch (backend) {
        .D3D11 => desc.vertex_func = .{ .source = pt_vs_hlsl, .entry = "main", .d3d11_target = "vs_5_0" },
        .METAL_MACOS, .METAL_IOS, .METAL_SIMULATOR => desc.vertex_func = .{ .source = pt_vs_msl, .entry = "main0" },
        else => desc.vertex_func = .{ .source = pt_vs_glsl },
    }
    return desc;
}

const pt_vs_hlsl =
    \\cbuffer vs_params : register(b0) {
    \\    row_major float4x4 mvp;
    \\    float4 right;
    \\    float4 up;
    \\    float4 time;
    \\};
    \\struct vs_in {
    \\    float3 start : TEXCOORD0;
    \\    float2 corner : TEXCOORD1;
    \\    float2 uv : TEXCOORD2;
    \\    float4 color : TEXCOORD3;
    \\    float3 velocity : TEXCOORD4;
    \\    float4 pparams : TEXCOORD5;
    \\};
    \\struct vs_out {
    \\    float2 uv : TEXCOORD0;
    \\    float4 color : TEXCOORD1;
    \\    float4 pos : SV_Position;
    \\};
    \\vs_out main(vs_in i) {
    \\    vs_out o;
    \\    float life = max(i.pparams.y, 0.001);
    \\    float age = fmod(time.x + i.pparams.x, life);
    \\    float size = i.pparams.z + i.pparams.w * age;
    \\    float3 p = i.start + i.velocity * age + right.xyz * i.corner.x * size + up.xyz * i.corner.y * size;
    \\    o.pos = mul(float4(p, 1.0), mvp);
    \\    o.uv = i.uv;
    \\    o.color = float4(i.color.rgb, i.color.a * (1.0 - age / life));
    \\    return o;
    \\}
;

const pt_vs_glsl =
    \\#version 430
    \\uniform vec4 vs_params[7];
    \\layout(location = 0) in vec3 start;
    \\layout(location = 1) in vec2 corner;
    \\layout(location = 2) in vec2 texcoord;
    \\layout(location = 3) in vec4 color0;
    \\layout(location = 4) in vec3 velocity;
    \\layout(location = 5) in vec4 pparams;
    \\layout(location = 0) out vec2 v_uv;
    \\layout(location = 1) out vec4 v_color;
    \\void main() {
    \\    mat4 mvp = mat4(vs_params[0], vs_params[1], vs_params[2], vs_params[3]);
    \\    float life = max(pparams.y, 0.001);
    \\    float age = mod(vs_params[6].x + pparams.x, life);
    \\    float size = pparams.z + pparams.w * age;
    \\    vec3 p = start + velocity * age + vs_params[4].xyz * corner.x * size + vs_params[5].xyz * corner.y * size;
    \\    gl_Position = mvp * vec4(p, 1.0);
    \\    v_uv = texcoord;
    \\    v_color = vec4(color0.rgb, color0.a * (1.0 - age / life));
    \\}
;

const pt_vs_msl =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\struct vs_params { float4x4 mvp; float4 right; float4 up; float4 time; };
    \\struct vs_in {
    \\    float3 start [[attribute(0)]];
    \\    float2 corner [[attribute(1)]];
    \\    float2 uv [[attribute(2)]];
    \\    float4 color [[attribute(3)]];
    \\    float3 velocity [[attribute(4)]];
    \\    float4 pparams [[attribute(5)]];
    \\};
    \\struct vs_out { float4 pos [[position]]; float2 uv; float4 color; };
    \\vertex vs_out main0(vs_in in [[stage_in]], constant vs_params& p [[buffer(0)]]) {
    \\    vs_out o;
    \\    float life = max(in.pparams.y, 0.001);
    \\    float age = fmod(p.time.x + in.pparams.x, life);
    \\    float size = in.pparams.z + in.pparams.w * age;
    \\    float3 q = in.start + in.velocity * age + p.right.xyz * in.corner.x * size + p.up.xyz * in.corner.y * size;
    \\    o.pos = p.mvp * float4(q, 1.0);
    \\    o.uv = in.uv;
    \\    o.color = float4(in.color.rgb, in.color.a * (1.0 - age / life));
    \\    return o;
    \\}
;

// ------------------------------------------------------------ 2D interface

/// Screen-space textured quads without vertex buffers: the vertex shader
/// builds the quad from the vertex index (6 vertices per draw).
pub const UiVsParams = extern struct {
    /// Clip-space corners: xy top-left, zw bottom-right.
    rect: [4]f32,
    /// Texture coordinates: xy top-left, zw bottom-right.
    uv: [4]f32,
};

pub const UiFsParams = extern struct {
    /// RGBA multiplier; may exceed 1 to brighten.
    tint: [4]f32,
};

pub fn uiShader(backend: sg.Backend) sg.ShaderDesc {
    var desc: sg.ShaderDesc = .{ .label = "ui" };
    desc.uniform_blocks[0] = .{ .stage = .VERTEX, .size = @sizeOf(UiVsParams), .hlsl_register_b_n = 0, .msl_buffer_n = 0 };
    desc.uniform_blocks[0].glsl_uniforms[0] = .{ .type = .FLOAT4, .array_count = 2, .glsl_name = "vs_params" };
    desc.uniform_blocks[1] = .{ .stage = .FRAGMENT, .size = @sizeOf(UiFsParams), .hlsl_register_b_n = 0, .msl_buffer_n = 0 };
    desc.uniform_blocks[1].glsl_uniforms[0] = .{ .type = .FLOAT4, .array_count = 1, .glsl_name = "fs_params" };
    desc.views[0] = .{ .texture = .{ .stage = .FRAGMENT, .image_type = ._2D, .sample_type = .FLOAT, .hlsl_register_t_n = 0, .msl_texture_n = 0 } };
    desc.samplers[0] = .{ .stage = .FRAGMENT, .sampler_type = .FILTERING, .hlsl_register_s_n = 0, .msl_sampler_n = 0 };
    desc.texture_sampler_pairs[0] = .{ .stage = .FRAGMENT, .view_slot = 0, .sampler_slot = 0, .glsl_name = "tex_smp" };
    switch (backend) {
        .D3D11 => {
            desc.vertex_func = .{ .source = ui_vs_hlsl, .entry = "main", .d3d11_target = "vs_5_0" };
            desc.fragment_func = .{ .source = ui_fs_hlsl, .entry = "main", .d3d11_target = "ps_5_0" };
        },
        .METAL_MACOS, .METAL_IOS, .METAL_SIMULATOR => {
            desc.vertex_func = .{ .source = ui_vs_msl, .entry = "main0" };
            desc.fragment_func = .{ .source = ui_fs_msl, .entry = "main0" };
        },
        else => {
            desc.vertex_func = .{ .source = ui_vs_glsl };
            desc.fragment_func = .{ .source = ui_fs_glsl };
        },
    }
    return desc;
}

const ui_vs_hlsl =
    \\cbuffer vs_params : register(b0) { float4 rect; float4 uvr; };
    \\struct vs_out { float2 uv : TEXCOORD0; float4 pos : SV_Position; };
    \\static const float2 corners[6] = { float2(0, 0), float2(1, 0), float2(1, 1), float2(0, 0), float2(1, 1), float2(0, 1) };
    \\vs_out main(uint vid : SV_VertexID) {
    \\    vs_out o;
    \\    float2 k = corners[vid % 6];
    \\    o.pos = float4(lerp(rect.xy, rect.zw, k), 0.5, 1.0);
    \\    o.uv = lerp(uvr.xy, uvr.zw, k);
    \\    return o;
    \\}
;

const ui_fs_hlsl =
    \\cbuffer fs_params : register(b0) { float4 tint; };
    \\Texture2D<float4> tex : register(t0);
    \\SamplerState smp : register(s0);
    \\float4 main(float2 uv : TEXCOORD0) : SV_Target0 {
    \\    return tex.Sample(smp, uv) * tint;
    \\}
;

const ui_vs_glsl =
    \\#version 430
    \\uniform vec4 vs_params[2];
    \\layout(location = 0) out vec2 v_uv;
    \\const vec2 corners[6] = vec2[6](vec2(0, 0), vec2(1, 0), vec2(1, 1), vec2(0, 0), vec2(1, 1), vec2(0, 1));
    \\void main() {
    \\    vec2 k = corners[gl_VertexID % 6];
    \\    gl_Position = vec4(mix(vs_params[0].xy, vs_params[0].zw, k), 0.5, 1.0);
    \\    v_uv = mix(vs_params[1].xy, vs_params[1].zw, k);
    \\}
;

const ui_fs_glsl =
    \\#version 430
    \\uniform vec4 fs_params[1];
    \\uniform sampler2D tex_smp;
    \\layout(location = 0) in vec2 v_uv;
    \\layout(location = 0) out vec4 frag_color;
    \\void main() {
    \\    frag_color = texture(tex_smp, v_uv) * fs_params[0];
    \\}
;

const ui_vs_msl =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\struct vs_params { float4 rect; float4 uvr; };
    \\struct vs_out { float2 uv [[user(locn0)]]; float4 pos [[position]]; };
    \\constant float2 corners[6] = { float2(0, 0), float2(1, 0), float2(1, 1), float2(0, 0), float2(1, 1), float2(0, 1) };
    \\vertex vs_out main0(uint vid [[vertex_id]], constant vs_params& p [[buffer(0)]]) {
    \\    vs_out o;
    \\    float2 k = corners[vid % 6];
    \\    o.pos = float4(mix(p.rect.xy, p.rect.zw, k), 0.5, 1.0);
    \\    o.uv = mix(p.uvr.xy, p.uvr.zw, k);
    \\    return o;
    \\}
;

const ui_fs_msl =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\struct fs_params { float4 tint; };
    \\struct ps_in { float2 uv [[user(locn0)]]; };
    \\fragment float4 main0(ps_in i [[stage_in]], constant fs_params& p [[buffer(0)]], texture2d<float> tex [[texture(0)]], sampler smp [[sampler(0)]]) {
    \\    return tex.sample(smp, i.uv) * p.tint;
    \\}
;

// ------------------------------------------------------------ world quads

/// A textured quad with its four world-space corners given as uniforms
/// (beams and shots; no vertex buffer, built from the vertex index).
pub const QuadVsParams = extern struct {
    mvp: [16]f32,
    /// Corners: 0 bottom-left, 1 bottom-right, 2 top-right, 3 top-left.
    corners: [4][4]f32,
    /// u0 v0 u1 v1.
    uv: [4]f32,
};

pub const QuadFsParams = extern struct {
    tint: [4]f32,
};

pub fn quadShader(backend: sg.Backend) sg.ShaderDesc {
    var desc: sg.ShaderDesc = .{ .label = "quad" };
    desc.uniform_blocks[0] = .{ .stage = .VERTEX, .size = @sizeOf(QuadVsParams), .hlsl_register_b_n = 0, .msl_buffer_n = 0 };
    desc.uniform_blocks[0].glsl_uniforms[0] = .{ .type = .FLOAT4, .array_count = 9, .glsl_name = "vs_params" };
    desc.uniform_blocks[1] = .{ .stage = .FRAGMENT, .size = @sizeOf(QuadFsParams), .hlsl_register_b_n = 0, .msl_buffer_n = 0 };
    desc.uniform_blocks[1].glsl_uniforms[0] = .{ .type = .FLOAT4, .array_count = 1, .glsl_name = "fs_params" };
    desc.views[0] = .{ .texture = .{ .stage = .FRAGMENT, .image_type = ._2D, .sample_type = .FLOAT, .hlsl_register_t_n = 0, .msl_texture_n = 0 } };
    desc.samplers[0] = .{ .stage = .FRAGMENT, .sampler_type = .FILTERING, .hlsl_register_s_n = 0, .msl_sampler_n = 0 };
    desc.texture_sampler_pairs[0] = .{ .stage = .FRAGMENT, .view_slot = 0, .sampler_slot = 0, .glsl_name = "tex_smp" };
    switch (backend) {
        .D3D11 => {
            desc.vertex_func = .{ .source = quad_vs_hlsl, .entry = "main", .d3d11_target = "vs_5_0" };
            desc.fragment_func = .{ .source = ui_fs_hlsl, .entry = "main", .d3d11_target = "ps_5_0" };
        },
        .METAL_MACOS, .METAL_IOS, .METAL_SIMULATOR => {
            desc.vertex_func = .{ .source = quad_vs_msl, .entry = "main0" };
            desc.fragment_func = .{ .source = ui_fs_msl, .entry = "main0" };
        },
        else => {
            desc.vertex_func = .{ .source = quad_vs_glsl };
            desc.fragment_func = .{ .source = ui_fs_glsl };
        },
    }
    return desc;
}

// Triangles 0-1-2 and 0-2-3; uv corners match.
const quad_vs_hlsl =
    \\cbuffer vs_params : register(b0) { row_major float4x4 mvp; float4 c[4]; float4 uvr; };
    \\struct vs_out { float2 uv : TEXCOORD0; float4 pos : SV_Position; };
    \\static const int idx[6] = { 0, 1, 2, 0, 2, 3 };
    \\static const float2 k[4] = { float2(0, 1), float2(1, 1), float2(1, 0), float2(0, 0) };
    \\vs_out main(uint vid : SV_VertexID) {
    \\    vs_out o;
    \\    int i = idx[vid % 6];
    \\    o.pos = mul(float4(c[i].xyz, 1.0), mvp);
    \\    o.uv = lerp(uvr.xy, uvr.zw, k[i]);
    \\    return o;
    \\}
;

const quad_vs_glsl =
    \\#version 430
    \\uniform vec4 vs_params[9];
    \\layout(location = 0) out vec2 v_uv;
    \\const int idx[6] = int[6](0, 1, 2, 0, 2, 3);
    \\const vec2 k[4] = vec2[4](vec2(0, 1), vec2(1, 1), vec2(1, 0), vec2(0, 0));
    \\void main() {
    \\    mat4 mvp = mat4(vs_params[0], vs_params[1], vs_params[2], vs_params[3]);
    \\    int i = idx[gl_VertexID % 6];
    \\    gl_Position = mvp * vec4(vs_params[4 + i].xyz, 1.0);
    \\    v_uv = mix(vs_params[8].xy, vs_params[8].zw, k[i]);
    \\}
;

const quad_vs_msl =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\struct vs_params { float4x4 mvp; float4 c[4]; float4 uvr; };
    \\struct vs_out { float2 uv [[user(locn0)]]; float4 pos [[position]]; };
    \\constant int idx[6] = { 0, 1, 2, 0, 2, 3 };
    \\constant float2 k[4] = { float2(0, 1), float2(1, 1), float2(1, 0), float2(0, 0) };
    \\vertex vs_out main0(uint vid [[vertex_id]], constant vs_params& p [[buffer(0)]]) {
    \\    vs_out o;
    \\    int i = idx[vid % 6];
    \\    o.pos = p.mvp * float4(p.c[i].xyz, 1.0);
    \\    o.uv = mix(p.uvr.xy, p.uvr.zw, k[i]);
    \\    return o;
    \\}
;
