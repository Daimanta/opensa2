//! Rendering on top of sokol_gfx. Kept separate from the `armada` library
//! so that the core (formats, assets, simulation) builds and tests without
//! a graphics stack.

pub const shaders = @import("shaders.zig");
pub const renderer = @import("renderer.zig");
pub const camera = @import("camera.zig");
pub const ui = @import("ui.zig");
pub const hud = @import("hud.zig");
pub const font = @import("font.zig");
pub const audio = @import("audio.zig");
pub const movie = @import("movie.zig");
/// Use as `.logger = .{ .func = render.log.func }` for sokol setup calls.
pub const log = @import("log.zig");

pub const Renderer = renderer.Renderer;
pub const GpuModel = renderer.GpuModel;
pub const Lines = renderer.Lines;
pub const LineVertex = renderer.LineVertex;
pub const Light = renderer.Light;
pub const OrbitCamera = camera.OrbitCamera;
pub const BillboardInstance = renderer.BillboardInstance;
pub const GpuBillboards = renderer.GpuBillboards;
pub const ParticleEmitter = renderer.ParticleEmitter;

/// sokol-gfx setup shared by the tools. The default pools (128 buffers,
/// 128 images) are far too small once every map object, ship sprite set
/// and texture has its own resources.
pub fn gfxDesc() @import("sokol").gfx.Desc {
    const sglue = @import("sokol").glue;
    return .{
        .environment = sglue.environment(),
        .logger = .{ .func = log.func },
        .buffer_pool_size = 8192,
        .image_pool_size = 4096,
        .view_pool_size = 8192,
        .sampler_pool_size = 64,
        .shader_pool_size = 32,
        .pipeline_pool_size = 64,
    };
}
