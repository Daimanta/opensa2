//! The in-game interface, built from the install's own definitions: the
//! layout in misc/gui_<race>.cfg (which includes gui_interface.cfg and
//! gui_glob16x12.cfg; positions on a 1600x1200 screen) and the panel
//! pieces in Sprites/gui_<race>.spr.
//!
//! A panel is `<name>PanelArea` (where on screen) plus `<pieces>Size`
//! pieces `<pieces>_N` (x y w h inside the panel), each drawn with the
//! sprite `<pieces>.N`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const armada = @import("armada");
const odf = armada.odf;
const ui = @import("ui.zig");
const font_mod = @import("font.zig");
pub const Font = font_mod.Font;

/// Sizes of the game's font (Sprites/FontFinal4_<size>.spr).
pub const font_sizes = [_]u8{ 10, 12, 13, 15, 16, 19, 20, 24 };

pub const Rect = ui.Rect;

/// Interface files per race: layout cfg and sprite table.
const races = [_]struct { []const u8, []const u8, []const u8 }{
    .{ "federation", "gui_fed.cfg", "gui_federation.spr" },
    .{ "klingon", "gui_kli.cfg", "gui_klingon.spr" },
    .{ "romulan", "gui_rom.cfg", "gui_romulan.spr" },
    .{ "borg", "gui_bor.cfg", "gui_borg.spr" },
    .{ "cardassian", "gui_cardassian.cfg", "gui_cardassian.spr" },
    .{ "species8472", "gui_species8472.cfg", "gui_species8472.spr" },
};

pub const Hud = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    db: odf.Database,
    layout: odf.Object,
    sprites: armada.sprites.Library,
    index: *const armada.textures.TextureIndex,
    textures: std.StringHashMapUnmanaged(?ui.Texture) = .empty,
    white: ui.Texture,
    screen: [2]f32,
    /// Seconds, for sprite animations (set by the caller each frame).
    time: f32 = 0,
    /// The game font, by `font_sizes` index (null: not found).
    fonts: [font_sizes.len]?Font = @splat(null),

    pub fn init(gpa: Allocator, io: Io, install_dir: Io.Dir, index: *const armada.textures.TextureIndex, race: []const u8) !Hud {
        var r = races[0];
        for (races) |x| if (std.ascii.eqlIgnoreCase(x[0], race)) {
            r = x;
        };
        var self: Hud = .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .db = .init(gpa),
            .layout = undefined,
            .sprites = .init(gpa),
            .index = index,
            .white = undefined,
            .screen = .{ 1600, 1200 },
        };
        errdefer {
            self.db.deinit();
            self.sprites.deinit();
            self.arena.deinit();
        }
        const a = self.arena.allocator();
        var misc = try armada.files.openDir(io, install_dir, "misc");
        defer misc.close(io);
        var it = misc.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or !std.ascii.endsWithIgnoreCase(entry.name, ".cfg")) continue;
            const src = try misc.readFileAlloc(io, entry.name, a, .limited(4 * 1024 * 1024));
            try self.db.add(entry.name, "misc", src);
        }
        self.layout = try self.db.resolve(gpa, r[1]);
        self.screen = .{ self.layout.getFloat("screenWidth") orelse 1600, self.layout.getFloat("screenHeight") orelse 1200 };

        var spr_dir = try armada.files.openDir(io, install_dir, "Sprites");
        defer spr_dir.close(io);
        for (font_sizes, 0..) |size, i| {
            var nb: [32]u8 = undefined;
            const name = std.fmt.bufPrint(&nb, "FontFinal4_{d}.spr", .{size}) catch continue;
            const src = spr_dir.readFileAlloc(io, name, a, .limited(1024 * 1024)) catch continue;
            self.fonts[i] = font_mod.parse(src);
        }
        var sit = spr_dir.iterate();
        while (try sit.next(io)) |entry| {
            // The race's interface sprites plus the shared ones.
            // The minimap's map sprites and icons (gui_map.spr).
            // ...and the cursors with their animations (cursor.spr is
            // included from sprites.spr; its flipbooks are in tex_anim.spr).
            const want = std.ascii.eqlIgnoreCase(entry.name, r[2]) or std.ascii.eqlIgnoreCase(entry.name, "gui_global.spr") or
                std.ascii.eqlIgnoreCase(entry.name, "gui_map.spr") or
                std.ascii.eqlIgnoreCase(entry.name, "cursor.spr") or std.ascii.eqlIgnoreCase(entry.name, "tex_anim.spr");
            if (!want) continue;
            const src = try spr_dir.readFileAlloc(io, entry.name, a, .limited(4 * 1024 * 1024));
            try self.sprites.add(try armada.spr.parse(a, src));
        }
        const pixel = [_]u8{ 255, 255, 255, 255 };
        self.white = ui.makeTexture(.{ .width = 1, .height = 1, .pixels = @constCast(&pixel), .has_alpha = true }, "hud-white");
        return self;
    }

    pub fn deinit(self: *Hud) void {
        var it = self.textures.valueIterator();
        while (it.next()) |t| if (t.*) |tex| tex.deinit();
        self.textures.deinit(self.gpa);
        self.white.deinit();
        odf.deinitObject(&self.layout, self.gpa);
        self.db.deinit();
        self.sprites.deinit();
        self.arena.deinit();
    }

    /// A translucent dark box in window pixels (overlays).
    pub fn hud_white_fill(self: *Hud, u: *const ui.Ui, x: f32, y: f32, w: f32, h: f32) void {
        u.fillWindow(&self.white, x, y, w, h, .{ 0, 0, 0.05, 0.85 });
    }

    /// `key = x y w h` from the layout.
    pub fn rect(self: *const Hud, key: []const u8) ?Rect {
        const toks = self.layout.getFirstList(key);
        if (toks.len < 4) return null;
        var v: [4]f32 = undefined;
        for (&v, toks[0..4]) |*x, t| x.* = odf.parseFloat(t.text) orelse return null;
        return .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3] };
    }

    /// First number of layout value `key`.
    pub fn number(self: *const Hud, key: []const u8) ?f32 {
        const toks = self.layout.getFirstList(key);
        if (toks.len < 1) return null;
        return odf.parseFloat(toks[0].text);
    }

    /// Whether the sprite table has `name`.
    /// Adds the sprites of table `name` (in Sprites/), e.g. a screen's own.
    pub fn addSprites(self: *Hud, install_dir: Io.Dir, name: []const u8) !void {
        var spr_dir = try armada.files.openDir(self.io, install_dir, "Sprites");
        defer spr_dir.close(self.io);
        const a = self.arena.allocator();
        var it = spr_dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (!std.ascii.eqlIgnoreCase(entry.name, name)) continue;
            const src = try spr_dir.readFileAlloc(self.io, entry.name, a, .limited(4 * 1024 * 1024));
            try self.sprites.add(try armada.spr.parse(a, src));
            return;
        }
        return error.FileNotFound;
    }

    pub fn hasSprite(self: *const Hud, name: []const u8) bool {
        return self.sprites.sprite(name) != null;
    }

    fn texture(self: *Hud, name: []const u8) ?*const ui.Texture {
        return self.textureKeyed(name, false);
    }

    /// Texture `name`; with `key_black`, black pixels made transparent
    /// (the sprite table's `@skip=(0,0,0)`), cached separately.
    fn textureKeyed(self: *Hud, name: []const u8, key_black: bool) ?*const ui.Texture {
        var kb: [160]u8 = undefined;
        const key = if (key_black) std.fmt.bufPrint(&kb, "{s}#key", .{name}) catch return null else name;
        const gop = self.textures.getOrPut(self.gpa, key) catch return null;
        if (!gop.found_existing) {
            gop.key_ptr.* = self.arena.allocator().dupe(u8, key) catch key;
            gop.value_ptr.* = null;
            if (self.index.load(self.gpa, self.io, name)) |img_const| {
                var img = img_const;
                defer img.deinit(self.gpa);
                if (key_black) {
                    var i: usize = 0;
                    while (i + 3 < img.pixels.len) : (i += 4) {
                        if (img.pixels[i] < 8 and img.pixels[i + 1] < 8 and img.pixels[i + 2] < 8) img.pixels[i + 3] = 0;
                    }
                    img.has_alpha = true;
                }
                gop.value_ptr.* = ui.makeTexture(img, "hud");
            } else |_| {}
        }
        if (gop.value_ptr.*) |*t| return t;
        return null;
    }

    /// Draws sprite `name` into `dst` (virtual screen).
    pub fn drawSprite(self: *Hud, u: *const ui.Ui, name: []const u8, dst: Rect, tint: [4]f32) bool {
        const sp = self.sprites.sprite(name) orelse return false;
        const tex = self.textureKeyed(sp.texture, sp.key_black) orelse return false;
        var uv = sp.uv(tex.width, tex.height);
        // Flipbooks (`@anim=`) shift the rectangle by whole frames.
        if (sp.anim.len > 0) if (self.sprites.animation(sp.anim)) |an| {
            const off = an.uvOffset(self.time);
            uv = .{ uv[0] + off[0], uv[1] + off[1], uv[2] + off[0], uv[3] + off[1] };
        };
        // The sprite table's material: additive sprites have black
        // backgrounds that must not show.
        u.drawBlended(tex, dst, .{ .x = uv[0] * tex.width, .y = uv[1] * tex.height, .w = (uv[2] - uv[0]) * tex.width, .h = (uv[3] - uv[1]) * tex.height }, tint, sp.blend == .additive);
        return true;
    }

    /// Draws cursor sprite `name` with its hotspot (`@origin`) at window
    /// point (x, y), `size` window pixels square; false if it is missing.
    pub fn drawCursor(self: *Hud, u: *const ui.Ui, name: []const u8, x: f32, y: f32, size: f32) bool {
        const sp = self.sprites.sprite(name) orelse return false;
        const k = size / @max(sp.rect[2], 1);
        const vx = (x - sp.origin[0] * k - u.offset[0]) / u.scale;
        const vy = (y - sp.origin[1] * k - u.offset[1]) / u.scale;
        return self.drawSprite(u, name, .{ .x = vx, .y = vy, .w = size / u.scale, .h = size / u.scale }, .{ 1, 1, 1, 1 });
    }

    /// Draws the left `frac` (0..1) of sprite `name` into the left part of
    /// `dst`: a bar filled that far.
    pub fn drawSpritePart(self: *Hud, u: *const ui.Ui, name: []const u8, dst: Rect, frac: f32, tint: [4]f32) bool {
        const f = std.math.clamp(frac, 0, 1);
        if (f <= 0) return true;
        const sp = self.sprites.sprite(name) orelse return false;
        const tex = self.texture(sp.texture) orelse return false;
        const uv = sp.uv(tex.width, tex.height);
        const src: Rect = .{ .x = uv[0] * tex.width, .y = uv[1] * tex.height, .w = (uv[2] - uv[0]) * tex.width * f, .h = (uv[3] - uv[1]) * tex.height };
        // In a spread panel the part moves with the whole bar, not with
        // its own middle, so it starts where the bar does.
        const pin = u.pinned(dst.x + dst.w / 2, dst.y + dst.h / 2);
        pin.drawBlended(tex, .{ .x = dst.x, .y = dst.y, .w = dst.w * f, .h = dst.h }, src, tint, sp.blend == .additive);
        return true;
    }

    /// Layout colour `key` ("r g b"), else `fallback`.
    pub fn colour(self: *const Hud, key: []const u8, fallback: [3]f32) [3]f32 {
        const toks = self.layout.getFirstList(key);
        var c = fallback;
        if (toks.len >= 3) for (&c, toks[0..3]) |*v, t| {
            v.* = odf.parseFloat(t.text) orelse v.*;
        };
        return c;
    }

    /// The game font whose glyphs are closest to `size` pixels high.
    pub fn font(self: *const Hud, size: f32) ?*const Font {
        var best: ?*const Font = null;
        var best_d: f32 = std.math.inf(f32);
        for (&self.fonts) |*f| if (f.*) |*ff| {
            const d = @abs(ff.height - size);
            if (d < best_d) {
                best = ff;
                best_d = d;
            }
        };
        return best;
    }

    /// Width of `text` in the font closest to `size` (virtual pixels).
    pub fn textWidth(self: *const Hud, size: f32, str: []const u8) f32 {
        const f = self.font(size) orelse return @as(f32, @floatFromInt(str.len)) * size * 0.5;
        return f.width(str) * size / f.height;
    }

    /// Draws `text` with its top-left at (x, y) on the virtual screen, in
    /// the game font scaled to `size` pixels high.
    pub fn text(self: *Hud, u: *const ui.Ui, size: f32, x: f32, y: f32, color: [4]f32, str: []const u8) void {
        self.textFrom(u, size, x, x, y, color, str);
    }

    /// `text` with its top-right at (`right`, y).
    pub fn textRight(self: *Hud, u: *const ui.Ui, size: f32, right: f32, y: f32, color: [4]f32, str: []const u8) void {
        self.textFrom(u, size, right - self.textWidth(size, str), right, y, color, str);
    }

    /// `text` starting at `x`, aligned at `edge` (Ui.pinnedText).
    fn textFrom(self: *Hud, u_in: *const ui.Ui, size: f32, x: f32, edge: f32, y: f32, color: [4]f32, str: []const u8) void {
        const f = self.font(size) orelse return;
        const scale = size / f.height;
        // The whole line moves in one piece, not letter by letter.
        const pin = u_in.pinnedText(x + self.textWidth(size, str) / 2, edge, y + size / 2);
        const u = &pin;
        var pen = x;
        // `^` underlines the character after it (PrintSetString 0x62922a:
        // a line along the glyph's foot, in the text's colour).
        var underline = false;
        for (str) |c| {
            if (c == '^') {
                underline = true;
                continue;
            }
            const g = f.glyph(c) orelse continue;
            if (underline) {
                underline = false;
                u.draw(&self.white, .{ .x = pen, .y = y + size - @max(1, size / 19), .w = g.w * scale, .h = @max(1, size / 19) }, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, color);
            }
            if (c != ' ') draw: {
                const page = f.pages[g.page];
                const tex = self.texture(page.texture) orelse break :draw;
                // Glyph positions refer to the page's reference size; the
                // texture may be stored larger.
                const sx = tex.width / page.reference[0];
                const sy = tex.height / page.reference[1];
                u.draw(tex, .{ .x = pen, .y = y, .w = g.w * scale, .h = f.height * scale }, .{ .x = g.x * sx, .y = g.y * sy, .w = g.w * sx, .h = f.height * sy }, color);
            }
            pen += g.w * scale;
        }
    }

    /// `text` centred in `area`.
    pub fn textCentered(self: *Hud, u: *const ui.Ui, size: f32, area: Rect, color: [4]f32, str: []const u8) void {
        const w = self.textWidth(size, str);
        const middle = area.x + area.w / 2;
        self.textFrom(u, size, middle - w / 2, middle, area.y + (area.h - size) / 2, color, str);
    }

    /// Draws panel `pieces` (e.g. "resourcePanel") inside `area_key`.
    pub fn drawPanel(self: *Hud, u: *const ui.Ui, area_key: []const u8, pieces: []const u8) void {
        self.drawPanelWide(u, area_key, pieces, 0);
    }

    /// `drawPanel`, `extra` virtual pixels wider on each side: the end
    /// pieces (at the panel's left and right edges) move out and the
    /// pieces between them stretch to fill.
    pub fn drawPanelWide(self: *Hud, u: *const ui.Ui, area_key: []const u8, pieces: []const u8, extra: f32) void {
        const area = self.rect(area_key) orelse return;
        var buf: [96]u8 = undefined;
        const size_key = std.fmt.bufPrint(&buf, "{s}Size", .{pieces}) catch return;
        const n: usize = @intCast(@max(self.layout.getInt(size_key) orelse 0, 0));
        // The pieces' sprites are "<name>.N", where the layout may name
        // them (objectivesBackgroundPanel = "objectives_panel").
        const named = self.layout.getList(pieces);
        const prefix = if (named.len > 0) std.mem.trim(u8, named[0].text, "\"") else pieces;
        // The span of the inner pieces (neither at the left nor the right
        // edge).
        var lo: f32 = area.w;
        var hi: f32 = 0;
        if (extra > 0) for (0..n) |i| {
            var kb: [96]u8 = undefined;
            const piece = self.rect(std.fmt.bufPrint(&kb, "{s}_{d}", .{ pieces, i }) catch continue) orelse continue;
            if (piece.x <= 0 or piece.x + piece.w >= area.w) continue;
            lo = @min(lo, piece.x);
            hi = @max(hi, piece.x + piece.w);
        };
        const k = if (hi > lo) (hi - lo + 2 * extra) / (hi - lo) else 1;
        for (0..n) |i| {
            var kb: [96]u8 = undefined;
            var sb: [96]u8 = undefined;
            const piece = self.rect(std.fmt.bufPrint(&kb, "{s}_{d}", .{ pieces, i }) catch continue) orelse continue;
            const sprite = std.fmt.bufPrint(&sb, "{s}.{d}", .{ prefix, i }) catch continue;
            var x = piece.x;
            var w = piece.w;
            if (extra > 0) {
                if (piece.x <= 0) {
                    x -= extra;
                } else if (piece.x + piece.w >= area.w) {
                    x += extra;
                } else {
                    x = lo - extra + (piece.x - lo) * k;
                    w = piece.w * k;
                }
            }
            _ = self.drawSprite(u, sprite, .{ .x = area.x + x, .y = area.y + piece.y, .w = w, .h = piece.h }, .{ 1, 1, 1, 1 });
        }
    }
};
