//! 2D interface drawing on a virtual 800x600 screen (the original's shell
//! resolution), scaled to the window with letterboxing.

const std = @import("std");
const sokol = @import("sokol");
const sg = sokol.gfx;
const armada = @import("armada");
const shaders = @import("shaders.zig");

pub const virtual_width: f32 = 800;
pub const virtual_height: f32 = 600;

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and py >= self.y and px < self.x + self.w and py < self.y + self.h;
    }
};

pub const Texture = struct {
    image: sg.Image,
    view: sg.View,
    width: f32,
    height: f32,

    pub fn deinit(self: Texture) void {
        sg.destroyView(self.view);
        sg.destroyImage(self.image);
    }
};

pub fn makeTexture(img: armada.image.Image, label: [*:0]const u8) Texture {
    const image = sg.makeImage(.{
        .width = @intCast(img.width),
        .height = @intCast(img.height),
        .pixel_format = .RGBA8,
        .data = .{ .ptr = img.pixels.ptr, .size = img.pixels.len },
        .label = label,
    });
    return .{
        .image = image,
        .view = sg.makeView(.{ .texture = .{ .image = image } }),
        .width = @floatFromInt(img.width),
        .height = @floatFromInt(img.height),
    };
}

pub const Ui = struct {
    pipeline: sg.Pipeline,
    /// Additive blending, for sprites whose material is additive (black
    /// is transparent).
    additive: sg.Pipeline,
    /// No blending: the texture's alpha is ignored (render targets, whose
    /// alpha is whatever the 3D materials wrote).
    solid: sg.Pipeline,
    sampler: sg.Sampler,
    /// Window pixels per virtual pixel, and the letterbox offset.
    scale: f32 = 1,
    offset: [2]f32 = .{ 0, 0 },
    /// Wide windows: what lies in an anchor's rectangle (virtual pixels)
    /// is drawn against the window's left or right edge instead of the
    /// centred 4:3 area, so corner panels stay in the corners. The layout
    /// itself is unchanged.
    anchors: [8]Anchor = undefined,
    anchor_count: usize = 0,
    spread: ?Spread = null,
    window: [2]f32 = .{ virtual_width, virtual_height },
    /// Virtual screen size (800x600 for the shell, 1600x1200 for the
    /// in-game interface, as its `screenWidth`/`screenHeight` say).
    virtual: [2]f32 = .{ virtual_width, virtual_height },

    pub fn init() Ui {
        var desc: sg.PipelineDesc = .{
            .shader = sg.makeShader(shaders.uiShader(sg.queryBackend())),
            .cull_mode = .NONE,
            .depth = .{ .compare = .ALWAYS, .write_enabled = false },
            .label = "ui",
        };
        desc.colors[0].blend = .{
            .enabled = true,
            .src_factor_rgb = .SRC_ALPHA,
            .dst_factor_rgb = .ONE_MINUS_SRC_ALPHA,
        };
        const alpha = sg.makePipeline(desc);
        desc.colors[0].blend = .{
            .enabled = true,
            .src_factor_rgb = .SRC_ALPHA,
            .dst_factor_rgb = .ONE,
        };
        desc.label = "ui-additive";
        const additive = sg.makePipeline(desc);
        desc.colors[0].blend = .{};
        desc.label = "ui-solid";
        return .{
            .pipeline = alpha,
            .additive = additive,
            .solid = sg.makePipeline(desc),
            .sampler = sg.makeSampler(.{
                .min_filter = .LINEAR,
                .mag_filter = .LINEAR,
                .wrap_u = .CLAMP_TO_EDGE,
                .wrap_v = .CLAMP_TO_EDGE,
                .label = "ui-sampler",
            }),
        };
    }

    pub fn deinit(self: *Ui) void {
        sg.destroyPipeline(self.pipeline);
        sg.destroyPipeline(self.additive);
        sg.destroyPipeline(self.solid);
        sg.destroySampler(self.sampler);
    }

    /// Call once per frame with the window size in pixels.
    pub fn begin(self: *Ui, width: f32, height: f32) void {
        self.window = .{ width, height };
        self.scale = @min(width / self.virtual[0], height / self.virtual[1]);
        self.offset = .{ (width - self.virtual[0] * self.scale) / 2, (height - self.virtual[1] * self.scale) / 2 };
    }

    pub const Anchor = struct { rect: Rect, side: enum { left, right } };

    /// Wide windows: what is drawn inside `rect` moves away from the
    /// virtual x `centre` by `k` - 1 times its distance from it (its own
    /// size kept), so the contents of a panel stretched `k` times as
    /// wide spread across it.
    pub const Spread = struct { rect: Rect, centre: f32, k: f32 };

    pub fn setAnchors(self: *Ui, list: []const Anchor) void {
        self.anchor_count = @min(list.len, self.anchors.len);
        @memcpy(self.anchors[0..self.anchor_count], list[0..self.anchor_count]);
    }

    fn shiftOf(self: *const Ui, a: Anchor) f32 {
        return switch (a.side) {
            .left => -self.offset[0],
            .right => self.offset[0],
        };
    }

    fn inside(r: Rect, x: f32, y: f32) bool {
        return x >= r.x and x <= r.x + r.w and y >= r.y and y <= r.y + r.h;
    }

    /// The horizontal shift (window pixels) of a virtual point.
    pub fn shiftAt(self: *const Ui, x: f32, y: f32) f32 {
        for (self.anchors[0..self.anchor_count]) |a| if (inside(a.rect, x, y)) return self.shiftOf(a);
        return self.spreadAt(x, y);
    }

    fn spreadAt(self: *const Ui, x: f32, y: f32) f32 {
        if (self.spread) |sp| if (inside(sp.rect, x, y)) return (x - sp.centre) * (sp.k - 1) * self.scale;
        return 0;
    }

    /// A copy that draws everything with the shift of virtual point
    /// (`x`, `y`): text moves as one piece, its letters kept together.
    pub fn pinned(self: *const Ui, x: f32, y: f32) Ui {
        var tmp = self.*;
        tmp.offset[0] += self.shiftAt(x, y);
        tmp.anchor_count = 0;
        tmp.spread = null;
        return tmp;
    }

    /// `pinned` for a line of text with its middle at `middle` and aligned
    /// at `edge` (its left or right end, or its middle). An anchor takes it
    /// by its middle; a spread panel moves it as its edge moves, so lines
    /// of different lengths in one column stay lined up.
    pub fn pinnedText(self: *const Ui, middle: f32, edge: f32, y: f32) Ui {
        for (self.anchors[0..self.anchor_count]) |a| if (inside(a.rect, middle, y)) return self.pinned(middle, y);
        var tmp = self.*;
        tmp.offset[0] += self.spreadAt(edge, y);
        tmp.anchor_count = 0;
        tmp.spread = null;
        return tmp;
    }

    /// Virtual screen position to window pixels.
    pub fn toWindow(self: *const Ui, x: f32, y: f32) [2]f32 {
        return .{ self.offset[0] + self.shiftAt(x, y) + x * self.scale, self.offset[1] + y * self.scale };
    }

    /// Draws a solid rectangle in window pixels with the 1x1 white texture.
    pub fn fillWindow(self: *const Ui, white: *const Texture, x: f32, y: f32, w: f32, h: f32, color: [4]f32) void {
        var tmp = self.*;
        tmp.scale = 1;
        tmp.offset = .{ 0, 0 };
        tmp.draw(white, .{ .x = x, .y = y, .w = w, .h = h }, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, color);
    }

    /// Window pixel position to virtual screen position.
    pub fn toVirtual(self: *const Ui, x: f32, y: f32) [2]f32 {
        const vy = (y - self.offset[1]) / self.scale;
        for (self.anchors[0..self.anchor_count]) |a| {
            const vx = (x - self.offset[0] - self.shiftOf(a)) / self.scale;
            if (inside(a.rect, vx, vy)) return .{ vx, vy };
        }
        if (self.spread) |sp| {
            // x = offset + vx s + (vx - c)(k - 1) s, solved for vx.
            const vx = ((x - self.offset[0]) / self.scale + sp.centre * (sp.k - 1)) / sp.k;
            if (inside(sp.rect, vx, vy)) return .{ vx, vy };
        }
        return .{ (x - self.offset[0]) / self.scale, vy };
    }

    /// Draws `src` (texture pixels) of `tex` into `dst` (virtual pixels).
    pub fn draw(self: *const Ui, tex: *const Texture, dst: Rect, src: Rect, tint: [4]f32) void {
        self.drawBlended(tex, dst, src, tint, false);
    }

    /// `draw`, added onto the screen instead of alpha-blended.
    pub fn drawBlended(self: *const Ui, tex: *const Texture, dst: Rect, src: Rect, tint: [4]f32, additive: bool) void {
        self.drawWith(if (additive) self.additive else self.pipeline, tex, dst, src, tint);
    }

    /// `draw`, replacing what is under it (alpha ignored).
    pub fn drawSolid(self: *const Ui, tex: *const Texture, dst: Rect, src: Rect, tint: [4]f32) void {
        self.drawWith(self.solid, tex, dst, src, tint);
    }

    fn drawWith(self: *const Ui, pip: sg.Pipeline, tex: *const Texture, dst: Rect, src: Rect, tint: [4]f32) void {
        // A piece goes with the anchor its centre is in.
        const shift = self.shiftAt(dst.x + dst.w / 2, dst.y + dst.h / 2);
        const x0 = self.offset[0] + shift + dst.x * self.scale;
        const y0 = self.offset[1] + dst.y * self.scale;
        const x1 = x0 + dst.w * self.scale;
        const y1 = y0 + dst.h * self.scale;
        const vs: shaders.UiVsParams = .{
            .rect = .{
                x0 / self.window[0] * 2 - 1, 1 - y0 / self.window[1] * 2,
                x1 / self.window[0] * 2 - 1, 1 - y1 / self.window[1] * 2,
            },
            .uv = .{
                src.x / tex.width,           src.y / tex.height,
                (src.x + src.w) / tex.width, (src.y + src.h) / tex.height,
            },
        };
        const fs: shaders.UiFsParams = .{ .tint = tint };
        sg.applyPipeline(pip);
        var bind: sg.Bindings = .{};
        bind.views[0] = tex.view;
        bind.samplers[0] = self.sampler;
        sg.applyBindings(bind);
        sg.applyUniforms(0, sg.asRange(&vs));
        sg.applyUniforms(1, sg.asRange(&fs));
        sg.draw(0, 6, 1);
    }

    /// Draws a whole texture with its top-left corner at (x, y).
    pub fn drawAt(self: *const Ui, tex: *const Texture, x: f32, y: f32) void {
        self.draw(tex, .{ .x = x, .y = y, .w = tex.width, .h = tex.height }, .{ .x = 0, .y = 0, .w = tex.width, .h = tex.height }, .{ 1, 1, 1, 1 });
    }
};
