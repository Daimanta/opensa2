//! The credits screen (the game's Show_Credits / Credits3D), drawn from
//! the install at run time:
//! - the MbgBlue.sod background box, turning by 0.01 rad/s about all
//!   three axes;
//! - the pages of Credits.txt (see armada.textseq) centred on their
//!   `@loc`, in font 1 (title, 15 px at 800 wide), 2 (big, 24 px) or the
//!   default font (10 px);
//! - the four logos of gui_credits.spr in the corners (128 units square,
//!   10 from the edges, on a 1600x1200 screen);
//! - GUI_CREDITSSCREEN_SKIP in the default font at the bottom.
//! Escape leaves, Space skips to the next page, Pause stops the pages.

const std = @import("std");
const screen = @import("screen.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const armada = @import("armada");
const render = @import("render");
const ui = render.ui;
const math = armada.math;
const textseq = armada.textseq;

/// Font heights (pixels at 800 wide) of the game's default, title and big
/// fonts.
const default_font = 10;
const title_font = 15;
const big_font = 24;

/// Units of the game's 1600x1200 2D screen per virtual (800x600) pixel.
const units: f32 = 2;

pub const Result = enum { none, close };

pub const Credits = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    index: armada.textures.TextureIndex,
    sprite_lib: armada.sprites.Library,
    hud: render.hud.Hud,
    renderer: render.Renderer,
    sky: ?render.GpuModel = null,
    player: textseq.Player,
    skip: []const u8 = "",
    /// Seconds since the screen opened (stopped while paused).
    clock: f32 = 0,
    paused: bool = false,
    /// The background's orientation.
    sky_matrix: math.Mat4 = math.identity,

    /// Loads everything; the caller keeps the result at a fixed address
    /// (the HUD refers to the texture index).
    pub fn init(self: *Credits, gpa: Allocator, io: Io, install_dir: Io.Dir) !void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .index = try armada.textures.TextureIndex.open(gpa, io, install_dir),
            .sprite_lib = armada.sprites.Library.init(gpa),
            .hud = undefined,
            .renderer = render.Renderer.init(gpa),
            .player = .{ .pages = &.{} },
        };
        errdefer {
            self.renderer.deinit();
            self.sprite_lib.deinit();
            self.index.deinit(self.io);
            self.arena.deinit();
        }
        self.hud = try render.hud.Hud.init(gpa, io, install_dir, &self.index, "federation");
        errdefer self.hud.deinit();
        self.hud.addSprites(install_dir, "gui_credits.spr") catch |err|
            std.debug.print("opensa2: no credits logos ({t})\n", .{err});
        const a = self.arena.allocator();

        if (readAnyCase(io, install_dir, "Credits.txt", a)) |src| {
            self.player.pages = try textseq.parse(a, src);
        } else |err| std.debug.print("opensa2: no Credits.txt ({t})\n", .{err});

        if (install_dir.readFileAlloc(io, "Dynamic_Localized_Strings.h", a, .limited(16 * 1024 * 1024))) |src| {
            const table = try armada.script.strings.parse(a, src);
            self.skip = table.get("GUI_CREDITSSCREEN_SKIP");
        } else |_| {}

        self.sky = self.loadSky(install_dir) catch |err| blk: {
            std.debug.print("opensa2: no credits background ({t})\n", .{err});
            break :blk null;
        };
    }

    fn loadSky(self: *Credits, install_dir: Io.Dir) !render.GpuModel {
        const a = self.arena.allocator();
        var sod_dir = try armada.files.openDir(self.io, install_dir, "SOD");
        defer sod_dir.close(self.io);
        const bytes = try readAnyCase(self.io, sod_dir, "MbgBlue.sod", a);
        const file = try armada.sod.parse(a, bytes);
        const m = try armada.model.build(a, &file, .{ .lod = null });
        return self.renderer.upload(self.io, &self.index, &self.sprite_lib, &m);
    }

    pub fn deinit(self: *Credits) void {
        if (self.sky) |*s| s.deinit(self.gpa);
        self.hud.deinit();
        self.renderer.deinit();
        self.sprite_lib.deinit();
        self.index.deinit(self.io);
        self.arena.deinit();
    }

    /// Escape leaves, Space shows the next page now, Pause pauses (the
    /// game's credits ignore clicks).
    pub fn keyDown(self: *Credits, k: screen.Key) Result {
        if (k.repeat) return .none;
        switch (k.code) {
            .escape => return .close,
            .space => self.advance(),
            .pause => self.togglePause(),
            else => {},
        }
        return .none;
    }

    /// Space: the next page now.
    pub fn advance(self: *Credits) void {
        self.player.advance(self.clock);
    }

    pub fn togglePause(self: *Credits) void {
        self.paused = !self.paused;
    }

    /// Draws a frame `f.dt` seconds after the last into the window; `u`
    /// has begun its frame.
    pub fn draw(self: *Credits, u: *const ui.Ui, f: screen.Frame) void {
        const dt: f32 = @floatCast(f.dt);
        const w = f.w;
        const h = f.h;
        // The background turns with real time, paused or not.
        const step = dt * 0.01;
        self.sky_matrix = math.mul(self.sky_matrix, euler(step, step, step));
        if (self.sky) |*sky| {
            const proj = self.renderer.projection(std.math.degreesToRadians(45), w / @max(h, 1), 10, 100_000);
            const scale = math.scaling(50_000 / @max(sky.radius, 1));
            self.renderer.drawSky(sky, proj, math.mul(self.sky_matrix, scale));
        }

        const logos = [_]struct { []const u8, f32, f32 }{
            .{ "MDSLogo", 10, 10 },
            .{ "ATVILogo", 1600 - 138, 10 },
            .{ "BINKLogo", 10, 1200 - 138 },
            .{ "GAMESPYLogo", 1600 - 138, 1200 - 138 },
        };
        for (logos) |l| _ = self.hud.drawSprite(u, l[0], .{ .x = l[1] / units, .y = l[2] / units, .w = 129.0 / units, .h = 129.0 / units }, .{ 1, 1, 1, 1 });

        if (!self.paused) self.clock += dt;
        if (self.player.update(self.clock)) |shown| {
            const p = shown.page;
            const size: f32 = switch (p.font) {
                1 => title_font,
                2 => big_font,
                else => default_font,
            };
            const color: [4]f32 = .{ p.colour[0] * shown.alpha, p.colour[1] * shown.alpha, p.colour[2] * shown.alpha, shown.alpha };
            self.block(u, size, p.loc[0] / units, p.loc[1] / units, color, p.text);
        }

        if (self.skip.len > 0) {
            // The game centres it in the band one line high, two lines
            // above the bottom edge.
            const y = (1200.0 - 2 * default_font * units) / units;
            self.hud.textCentered(u, default_font, .{ .x = 0, .y = y, .w = 800, .h = default_font }, .{ 1, 1, 1, 1 }, self.skip);
        }
    }

    /// Lines of `text` centred on (cx, cy), each centred across.
    fn block(self: *Credits, u: *const ui.Ui, size: f32, cx: f32, cy: f32, color: [4]f32, text: []const u8) void {
        const lines = std.mem.count(u8, text, "\n") + 1;
        var y = cy - @as(f32, @floatFromInt(lines)) * size / 2;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| : (y += size) {
            const lw = self.hud.textWidth(size, line);
            self.hud.text(u, size, cx - lw / 2, y, color, line);
        }
    }
};

/// Rotation by `x`, `y` and `z` radians about the three axes.
fn euler(x: f32, y: f32, z: f32) math.Mat4 {
    const cx = @cos(x);
    const sx = @sin(x);
    const cy = @cos(y);
    const sy = @sin(y);
    const cz = @cos(z);
    const sz = @sin(z);
    const rx: math.Mat4 = .{ 1, 0, 0, 0, 0, cx, sx, 0, 0, -sx, cx, 0, 0, 0, 0, 1 };
    const ry: math.Mat4 = .{ cy, 0, -sy, 0, 0, 1, 0, 0, sy, 0, cy, 0, 0, 0, 0, 1 };
    const rz: math.Mat4 = .{ cz, sz, 0, 0, -sz, cz, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    return math.mul(rz, math.mul(ry, rx));
}

/// Reads `name` from `dir`, matching the file name case-insensitively.
fn readAnyCase(io: Io, dir: Io.Dir, name: []const u8, a: Allocator) ![]u8 {
    const limit: Io.Limit = .limited(16 << 20);
    if (dir.readFileAlloc(io, name, a, limit)) |bytes| return bytes else |_| {}
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .file and std.ascii.eqlIgnoreCase(entry.name, name))
            return dir.readFileAlloc(io, entry.name, a, limit);
    }
    return error.FileNotFound;
}
