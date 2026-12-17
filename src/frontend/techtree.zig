//! The Technology Tree window of the in-game menu (do_TechTreeWindow
//! 0x5de0a0, TechTreeWindowDlgProc): multiconnect\TechTree.bmp, the title,
//! the player's tree as text (armada.sim.techtext) in a 600 x 420 box with
//! scroll bars, and OK. See docs/re/techtree.md.
//!
//! The game shows the text in a Courier 12 edit box, 75 columns and 33
//! lines at a time, grey (sStaticTextColor 0x6c6c6c) on black. opensa2
//! draws it in sokol's fixed-width debug font, a column 8 pixels wide.

const std = @import("std");
const screen = @import("screen.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const armada = @import("armada");
const render = @import("render");
const ui = render.ui;
const sokol = @import("sokol");
const sdtx = sokol.debugtext;
const single = @import("single.zig");

/// The text box (MoveWindow of control 0x841), its visible columns and
/// lines (0x724d90, 0x724d8c).
const box: ui.Rect = .{ .x = 85, .y = 80, .w = 600, .h = 420 };
const columns = 75;
const rows = 33;
const row_h: f32 = box.h / rows;
const col_w: f32 = box.w / columns;

/// Controls: OK (LARGE_BUTTON_A, centred, bottom at 590), the vertical
/// arrows at x 702 (y 82 and 482), the horizontal ones at y 520 (x 85 and
/// 660), each 19 x 15 or 15 x 19.
const ok: ui.Rect = .{ .x = (800 - 172) / 2, .y = 590 - 22, .w = 172, .h = 22 };
const up: ui.Rect = .{ .x = 702, .y = 82, .w = 19, .h = 15 };
const down: ui.Rect = .{ .x = 702, .y = 482, .w = 19, .h = 15 };
const left: ui.Rect = .{ .x = 85, .y = 520, .w = 15, .h = 19 };
const right: ui.Rect = .{ .x = 660, .y = 520, .w = 15, .h = 19 };
const vbar: ui.Rect = .{ .x = 702, .y = 97, .w = 19, .h = 385 };
const hbar: ui.Rect = .{ .x = 100, .y = 520, .w = 560, .h = 19 };

const text_grey: [3]f32 = .{ 0x6c.0 / 255.0, 0x6c.0 / 255.0, 0x6c.0 / 255.0 };
const title_white: [4]f32 = .{ 1, 1, 1, 1 };
const button_text: [4]f32 = .{ 0x9d.0 / 255.0, 0xa1.0 / 255.0, 0xa6.0 / 255.0, 1 };

const Bitmap = enum { background, ok, ok_over, ok_down, up, up_over, down, down_over, vtab, left, left_over, right, right_over, htab, hbar };
const bitmap_paths = [_][]const u8{
    "multiconnect/TechTree.bmp",
    "SharedButtons/largecenter.bmp",
    "SharedButtons/largecenter_high.BMP",
    "SharedButtons/largecenterh.bmp",
    "SharedButtons/scrollbars/medscrtabtop.bmp",
    "SharedButtons/scrollbars/medscrtabtop_high.BMP",
    "SharedButtons/scrollbars/medscrtabbott.bmp",
    "SharedButtons/scrollbars/medscrtabbott_high.BMP",
    "SharedButtons/scrollbars/medscrollslider.bmp",
    "SharedButtons/scrollbars/medscrolltableft.bmp",
    "SharedButtons/scrollbars/medscrolltableft_high.BMP",
    "SharedButtons/scrollbars/medscrolltabright.bmp",
    "SharedButtons/scrollbars/medscrolltabright_high.BMP",
    "SharedButtons/scrollbars/medscrollsliderlr.bmp",
    "SharedButtons/scrollbars/medscrollbarlr.bmp",
};

const Button = enum { ok, up, down, left, right };

pub const Result = enum { none, close };

pub const TechTree = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    index: armada.textures.TextureIndex,
    hud: render.hud.Hud,
    labels: armada.labelmap.LabelMap = .{},
    bitmaps: [bitmap_paths.len]?ui.Texture = @splat(null),
    lines: [][]const u8 = &.{},
    widest: usize = 0,
    /// First line and column shown.
    top: usize = 0,
    column: usize = 0,
    hover: ?Button = null,
    pressed: ?Button = null,
    audio: ?*render.audio.Audio = null,
    button_gain: f32 = 1,

    /// `text`: the tree (techtext.toText), or null when there is none
    /// (TECHTREE_UNAVAILABLE). The caller keeps the result in place.
    pub fn init(self: *TechTree, gpa: Allocator, io: Io, install_dir: Io.Dir, text: ?[]const u8) !void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .index = try armada.textures.TextureIndex.open(gpa, io, install_dir),
            .hud = undefined,
        };
        errdefer {
            self.index.deinit(io);
            self.arena.deinit();
        }
        self.hud = try render.hud.Hud.init(gpa, io, install_dir, &self.index, "federation");
        const a = self.arena.allocator();
        if (install_dir.readFileAlloc(io, "label.map", a, .limited(4 * 1024 * 1024))) |src| {
            self.labels = try armada.labelmap.parse(a, src);
        } else |_| {}
        // The caller's text goes away after init: keep a copy.
        var body: []const u8 = try a.dupe(u8, text orelse "");
        if (text == null) {
            if (install_dir.readFileAlloc(io, "Dynamic_Localized_Strings.h", a, .limited(16 * 1024 * 1024))) |src| {
                const strings = try armada.script.strings.parse(a, src);
                body = strings.get("TECHTREE_UNAVAILABLE");
            } else |_| {}
        }
        var list: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |line| {
            const l = std.mem.trimEnd(u8, line, "\r");
            self.widest = @max(self.widest, l.len);
            try list.append(a, l);
        }
        self.lines = list.items;
        var bitmaps = armada.files.openDir(io, install_dir, "bitmaps") catch return;
        defer bitmaps.close(io);
        for (bitmap_paths, 0..) |path, i| self.bitmaps[i] = single.loadKeyed(gpa, io, bitmaps, path);
    }

    pub fn deinit(self: *TechTree) void {
        for (&self.bitmaps) |*b| if (b.*) |t| t.deinit();
        self.hud.deinit();
        self.index.deinit(self.io);
        self.arena.deinit();
    }

    fn bitmap(self: *TechTree, b: Bitmap) ?*const ui.Texture {
        if (self.bitmaps[@backingInt(b)]) |*t| return t;
        return null;
    }

    fn buttonAt(x: f32, y: f32) ?Button {
        inline for (.{ .{ ok, Button.ok }, .{ up, Button.up }, .{ down, Button.down }, .{ left, Button.left }, .{ right, Button.right } }) |c| {
            if (c[0].contains(x, y)) return c[1];
        }
        return null;
    }

    fn play(self: *TechTree, name: []const u8) void {
        if (self.audio) |a| a.playTagged(name, self.button_gain, 0, -1);
    }

    pub fn mouseMove(self: *TechTree, x: f32, y: f32) void {
        const was = self.hover;
        self.hover = buttonAt(x, y);
        if (self.hover) |h| if (was != h) self.play("cornron.wav");
    }

    pub fn mouseDown(self: *TechTree, x: f32, y: f32) void {
        self.pressed = buttonAt(x, y) orelse return;
        self.play("cornrclk.wav");
    }

    pub fn mouseUp(self: *TechTree, x: f32, y: f32) Result {
        const p = self.pressed orelse return .none;
        self.pressed = null;
        if (buttonAt(x, y) != p) return .none;
        switch (p) {
            .ok => return .close,
            .up => self.scrollBy(-1, 0),
            .down => self.scrollBy(1, 0),
            .left => self.scrollBy(0, -1),
            .right => self.scrollBy(0, 1),
        }
        return .none;
    }

    /// Scrolls by lines and columns, kept within the text.
    /// The wheel moves three rows or columns at a time.
    pub fn wheel(self: *TechTree, dx: f32, dy: f32) void {
        self.scrollBy(screen.rows(dy) * 3, screen.rows(dx) * 3);
    }

    /// Escape or Enter: OK; the arrows and Page Up/Down scroll.
    pub fn keyDown(self: *TechTree, k: screen.Key) Result {
        switch (k.code) {
            .escape, .enter => if (!k.repeat) return .close,
            .up => self.scrollBy(-1, 0),
            .down => self.scrollBy(1, 0),
            .left => self.scrollBy(0, -1),
            .right => self.scrollBy(0, 1),
            .page_up => self.scrollBy(-33, 0),
            .page_down => self.scrollBy(33, 0),
            else => {},
        }
        return .none;
    }

    pub fn scrollBy(self: *TechTree, dy: i32, dx: i32) void {
        const max_top = self.lines.len -| rows;
        const max_col = self.widest -| columns;
        self.top = @intCast(std.math.clamp(@as(i64, @intCast(self.top)) + dy, 0, @as(i64, @intCast(max_top))));
        self.column = @intCast(std.math.clamp(@as(i64, @intCast(self.column)) + dx, 0, @as(i64, @intCast(max_col))));
    }

    fn drawButton(self: *TechTree, u: *const ui.Ui, r: ui.Rect, id: Button, normal: Bitmap, over: Bitmap, pressed: ?Bitmap) void {
        const is_over = self.hover == id;
        const b = if (is_over and self.pressed == id and pressed != null) pressed.? else if (is_over) over else normal;
        if (self.bitmap(b)) |t| u.draw(t, r, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
    }

    /// Draws the window; the text goes through sokol's debug text, drawn
    /// by the caller's sdtx.draw().
    pub fn draw(self: *TechTree, u: *const ui.Ui, frame: screen.Frame) void {
        const window: [2]f32 = .{ frame.w, frame.h };
        if (self.bitmap(.background)) |t| u.drawAt(t, 0, 0);
        u.draw(&self.hud.white, box, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .{ 0, 0, 0, 1 });
        const title = self.labels.get("techtree_window", "title");
        self.hud.text(u, 16, (798 - self.hud.textWidth(16, title)) / 2, 45, title_white, title);
        self.drawButton(u, ok, .ok, .ok, .ok_over, .ok_down);
        self.hud.textCentered(u, 13, ok, button_text, self.labels.get("techtree_window", "OK_button"));
        self.drawButton(u, up, .up, .up, .up_over, null);
        self.drawButton(u, down, .down, .down, .down_over, null);
        self.drawButton(u, left, .left, .left, .left_over, null);
        self.drawButton(u, right, .right, .right, .right_over, null);
        if (self.bitmap(.hbar)) |t| u.draw(t, hbar, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        // The slider tabs, where the view is in the text.
        if (self.lines.len > rows) if (self.bitmap(.vtab)) |t| {
            const f = @as(f32, @floatFromInt(self.top)) / @as(f32, @floatFromInt(self.lines.len - rows));
            u.draw(t, .{ .x = vbar.x, .y = vbar.y + f * (vbar.h - 15), .w = 19, .h = 15 }, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        };
        if (self.widest > columns) if (self.bitmap(.htab)) |t| {
            const f = @as(f32, @floatFromInt(self.column)) / @as(f32, @floatFromInt(self.widest - columns));
            u.draw(t, .{ .x = hbar.x + f * (hbar.w - 15), .y = hbar.y, .w = 15, .h = 19 }, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        };
        // The text: canvas pixels = virtual pixels, an 8-pixel cell a
        // column.
        const origin = u.toWindow(0, 0);
        const corner = u.toWindow(800, 600);
        const scale = (corner[0] - origin[0]) / 800;
        if (scale <= 0) return;
        sdtx.canvas(window[0] / scale, window[1] / scale);
        sdtx.origin(origin[0] / scale / 8, origin[1] / scale / 8);
        sdtx.font(0);
        sdtx.color3f(text_grey[0], text_grey[1], text_grey[2]);
        for (self.lines[@min(self.top, self.lines.len)..], 0..) |line, i| {
            if (i >= rows) break;
            const shown = if (self.column < line.len) line[self.column..@min(line.len, self.column + columns)] else "";
            if (shown.len == 0) continue;
            sdtx.pos(box.x / col_w, (box.y + @as(f32, @floatFromInt(i)) * row_h + (row_h - 8) / 2) / 8);
            sdtx.print("{s}", .{shown});
        }
    }
};
