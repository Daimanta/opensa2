//! The single player menu (the game's do_single / SingleDlgProc), drawn
//! from the install at run time:
//! - singleplay.bmp with the four campaign videos in the corners
//!   (Tutorial, Federation, Klingon, Borg; 320x220 at (28,20), (431,20),
//!   (28,350), (431,350)), looping all the time. Hovering a campaign
//!   shows its Glow video instead at the same frame, its race symbol (84x84
//!   at (358,244), played once) over the centre and its name below
//!   (single_player/<campaign> at (200,332), 400 wide, white).
//! - With nothing hovered the centre shows center.bmp at (323,241).
//! - Klingon and Borg are covered by their grey pictures until the
//!   campaign before them is complete (save/shell.set).
//! - Previous Menu (Largeleft at (28,570)) and Load Game (largeright at
//!   (600,570)).
//!
//! Clicking a campaign opens the mission select window over the screen
//! (MissionSelectDlgProc): MissionSelectBG.bmp (230x445) at (270,60), the
//! title in black, up to ten mission fields (MissionField.bmp, 173x17,
//! from (29,64) every 32) named by label.map's mission_select/<mission>,
//! and OK / Cancel (smallleft at (8,413), smallright at (118,413)). The
//! campaign's missions come from mshell.set; fields past the player's
//! progress are hidden (ShellButton::HideButton; all tutorials show). A click selects a
//! mission (it stays pressed); OK starts it.

const std = @import("std");
const screen = @import("screen.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const armada = @import("armada");
const render = @import("render");
const ui = render.ui;
const Movie = render.movie.Movie;
const campaign = armada.campaign;
pub const Campaign = campaign.Campaign;
const Progress = campaign.Progress;

const areas = [4]ui.Rect{
    .{ .x = 28, .y = 20, .w = 320, .h = 220 },
    .{ .x = 431, .y = 20, .w = 320, .h = 220 },
    .{ .x = 28, .y = 350, .w = 320, .h = 220 },
    .{ .x = 431, .y = 350, .w = 320, .h = 220 },
};
const videos = [4][]const u8{ "Tutorial.bik", "Federation.bik", "Klingon.bik", "Borg.bik" };
const glows = [4][]const u8{ "TutorialGlow.bik", "FedGlow.bik", "KlingonGlow.bik", "BorgGlow.bik" };
const symbols = [4][]const u8{ "starfleetsymbol.bik", "fedsymbol.bik", "klingonsymbol.bik", "borgsymbol.bik" };
const names = [4][]const u8{ "tutorials", "federation_campaign", "klingon_campaign", "borg_campaign" };

const symbol_at: [2]f32 = .{ 358, 244 };
const center_at: [2]f32 = .{ 323, 241 };
const caption: ui.Rect = .{ .x = 200, .y = 332, .w = 400, .h = 16 };

const previous_area: ui.Rect = .{ .x = 28, .y = 570, .w = 172, .h = 22 };
const load_area: ui.Rect = .{ .x = 600, .y = 570, .w = 172, .h = 22 };

/// The mission select window and its parts (window coordinates).
const select_at: [2]f32 = .{ 270, 60 };
const select_size: [2]f32 = .{ 230, 445 };
const field_x = 29;
const field_y = 64;
const field_step = 32;
const field_w = 173;
const field_h = 17;
const ok_area: ui.Rect = .{ .x = 8, .y = 413, .w = 104, .h = 22 };
const cancel_area: ui.Rect = .{ .x = 118, .y = 413, .w = 104, .h = 22 };

const button_text: [4]f32 = .{ 0x9d.0 / 255.0, 0xa1.0 / 255.0, 0xa6.0 / 255.0, 1 };

const Bitmap = enum {
    background,
    center,
    klingon_gray,
    borg_gray,
    left,
    left_over,
    left_down,
    right,
    right_over,
    right_down,
    select_bg,
    field,
    field_on,
    field_off,
    small_left,
    small_left_over,
    small_left_down,
    small_right,
    small_right_over,
    small_right_down,
};
const bitmap_paths = [_][]const u8{
    "single/singleplay.bmp",
    "single/center.bmp",
    "single/KLINGONGRAY.bmp",
    "single/BORGGRAY.bmp",
    "SharedButtons/Largeleft.bmp",
    "SharedButtons/Largeleft_high.BMP",
    "SharedButtons/LargeleftH.bmp",
    "SharedButtons/largeright.bmp",
    "SharedButtons/largeright_high.BMP",
    "SharedButtons/largerightH.bmp",
    "MissionSelect/MissionSelectBG.bmp",
    "MissionSelect/MissionField.bmp",
    "MissionSelect/MissionFieldH.bmp",
    "MissionSelect/MissionFieldDisabled.bmp",
    "SharedButtons/smallleft.bmp",
    "SharedButtons/smallleft_high.BMP",
    "SharedButtons/smallleftH.bmp",
    "SharedButtons/smallright.bmp",
    "SharedButtons/smallright_high.BMP",
    "SharedButtons/smallrightH.bmp",
};

/// What the caller should do after an event.
pub const Result = union(enum) {
    none,
    close,
    load_game,
    /// OK in mission select: start mission `index` of `campaign` (its
    /// mshell.set name).
    mission: struct { campaign: Campaign, index: usize, name: []const u8 },
};

const Button = enum { previous, load, ok, cancel };

pub const Single = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    index: armada.textures.TextureIndex,
    hud: render.hud.Hud,
    labels: armada.labelmap.LabelMap = .{},
    bitmaps: [bitmap_paths.len]?ui.Texture = @splat(null),
    video: [4]?Movie = @splat(null),
    glow: [4]?Movie = @splat(null),
    symbol: [4]?Movie = @splat(null),
    progress: Progress = .{},
    missions: [4][]const []const u8 = @splat(&.{}),
    /// The campaign whose mission select window is open.
    select: ?Campaign = null,
    selected: ?usize = null,
    hover_field: ?usize = null,
    hover: ?Campaign = null,
    hover_button: ?Button = null,
    pressed: ?Button = null,
    button_gain: f32 = 1,
    audio: ?*render.audio.Audio = null,
    /// The last keys typed, for the shell's cheat codes (as the game's
    /// dialogs keep them: MapVirtualKey, so letters in upper case).
    typed: [13]u8 = @splat(0),
    /// Called when a cheat code changes the progress (to save it).
    on_progress: ?*const fn (Progress) void = null,

    /// Loads everything; the caller keeps the result at a fixed address.
    /// Without `tables` (no binkw32.dll) the campaigns show no videos.
    /// `progress` and `missions` come from the caller (opensa2's own
    /// shell.set and the install's mshell.set).
    pub fn init(self: *Single, gpa: Allocator, io: Io, install_dir: Io.Dir, tables: ?*const armada.bink_tables.Tables, progress: Progress, missions: [4][]const []const u8) !void {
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
        self.progress = progress;
        self.missions = missions;

        var bitmaps = armada.files.openDir(io, install_dir, "bitmaps") catch return;
        defer bitmaps.close(io);
        for (bitmap_paths, 0..) |path, i| self.bitmaps[i] = loadKeyed(gpa, io, bitmaps, path);
        const t = tables orelse return;
        var single = armada.files.openDir(io, bitmaps, "single") catch return;
        defer single.close(io);
        for (0..4) |i| {
            self.video[i] = openMovie(gpa, io, single, t, videos[i]);
            self.glow[i] = openMovie(gpa, io, single, t, glows[i]);
            self.symbol[i] = openMovie(gpa, io, single, t, symbols[i]);
        }
    }

    pub fn deinit(self: *Single) void {
        for ([_]*[4]?Movie{ &self.video, &self.glow, &self.symbol }) |set| {
            for (set) |*m| if (m.*) |*mv| mv.deinit();
        }
        for (&self.bitmaps) |*b| if (b.*) |tx| tx.deinit();
        self.hud.deinit();
        self.index.deinit(self.io);
        self.arena.deinit();
    }

    fn bitmap(self: *Single, b: Bitmap) ?*const ui.Texture {
        if (self.bitmaps[@backingInt(b)]) |*t| return t;
        return null;
    }

    fn campaignAt(self: *const Single, x: f32, y: f32) ?Campaign {
        for (areas, 0..) |r, i| {
            const c: Campaign = @fromBackingInt(@intCast(i));
            if (r.contains(x, y) and self.progress.unlocked(c)) return c;
        }
        return null;
    }

    fn buttonAt(x: f32, y: f32) ?Button {
        if (previous_area.contains(x, y)) return .previous;
        if (load_area.contains(x, y)) return .load;
        return null;
    }

    fn play(self: *Single, name: []const u8) void {
        if (self.audio) |a| a.playTagged(name, self.button_gain, 0, -1);
    }

    fn local(x: f32, y: f32) [2]f32 {
        return .{ x - select_at[0], y - select_at[1] };
    }

    fn fieldAt(self: *const Single, x: f32, y: f32) ?usize {
        const c = self.select orelse return null;
        const p = local(x, y);
        for (0..self.missions[@backingInt(c)].len) |k| {
            const r: ui.Rect = .{ .x = field_x, .y = field_y + @as(f32, @floatFromInt(k)) * field_step, .w = field_w, .h = field_h };
            if (r.contains(p[0], p[1])) return if (self.progress.open(c, k)) k else null;
        }
        return null;
    }

    fn selectButtonAt(x: f32, y: f32) ?Button {
        const p = local(x, y);
        if (ok_area.contains(p[0], p[1])) return .ok;
        if (cancel_area.contains(p[0], p[1])) return .cancel;
        return null;
    }

    /// Escape: closes mission select, else leaves the screen.
    /// Escape: back.
    pub fn keyDown(self: *Single, k: screen.Key) Result {
        return if (k.code == .escape and !k.repeat) self.back() else .none;
    }

    /// Typing: MODUSOPERANDI on the campaign screen opens every mission
    /// (SingleDlgProc, GiveAllMissions); LINUSISAD00D in mission select
    /// opens the open campaign's next one (MissionSelectDlgProc,
    /// AdvanceOneMission).
    pub fn char(self: *Single, c: u32) void {
        const k: u8 = if (c < 128 and std.ascii.isAlphanumeric(@intCast(c))) std.ascii.toUpper(@intCast(c)) else 0;
        std.mem.copyForwards(u8, self.typed[0 .. self.typed.len - 1], self.typed[1..]);
        self.typed[self.typed.len - 1] = k;
        if (self.select) |camp| {
            if (!std.mem.endsWith(u8, &self.typed, "LINUSISAD00D")) return;
            _ = self.progress.advanceOne(camp, self.missions[@backingInt(camp)].len);
        } else {
            if (!std.mem.endsWith(u8, &self.typed, "MODUSOPERANDI")) return;
            var counts: [4]usize = undefined;
            for (&counts, self.missions) |*n, m| n.* = m.len;
            self.progress.giveAll(counts);
        }
        self.typed = @splat(0);
        if (self.on_progress) |f| f(self.progress);
    }

    pub fn back(self: *Single) Result {
        if (self.select != null) {
            self.select = null;
            return .none;
        }
        return .close;
    }

    pub fn mouseMove(self: *Single, x: f32, y: f32) void {
        if (self.select != null) {
            self.hover = null;
            // The mission entries are buttons too: moving onto one plays
            // the same hover sound as OK and Cancel.
            const was_field = self.hover_field;
            self.hover_field = self.fieldAt(x, y);
            if (self.hover_field) |f| if (was_field != f) self.play("cornron.wav");
            const was_button = self.hover_button;
            self.hover_button = selectButtonAt(x, y);
            if (self.hover_button) |b| if (was_button != b) self.play("cornron.wav");
            return;
        }
        const was = self.hover;
        self.hover = self.campaignAt(x, y);
        // A newly hovered campaign plays its symbol from the start.
        if (self.hover) |c| if (was != c) if (self.symbol[@backingInt(c)]) |*m| m.rewind();
        const was_button = self.hover_button;
        self.hover_button = buttonAt(x, y);
        if (self.hover_button) |b| if (was_button != b) self.play("cornron.wav");
    }

    pub fn mouseDown(self: *Single, x: f32, y: f32) void {
        if (self.select != null) {
            if (self.fieldAt(x, y)) |k| {
                self.selected = k;
                self.play("cornrclk.wav");
                return;
            }
            self.pressed = selectButtonAt(x, y);
            if (self.pressed != null) self.play("cornrclk.wav");
            return;
        }
        self.pressed = buttonAt(x, y);
        if (self.pressed != null) self.play("cornrclk.wav");
    }

    /// A click on a campaign opens it (the game's SetupMission, on button
    /// release); the buttons act on release over them.
    pub fn mouseUp(self: *Single, x: f32, y: f32) Result {
        const p = self.pressed;
        self.pressed = null;
        if (self.select) |c| {
            const b = p orelse return .none;
            if (selectButtonAt(x, y) != b) return .none;
            switch (b) {
                .ok => {
                    // OK with nothing selected closes, as the game's.
                    const k = self.selected orelse {
                        self.select = null;
                        return .none;
                    };
                    self.select = null;
                    return .{ .mission = .{ .campaign = c, .index = k, .name = self.missions[@backingInt(c)][k] } };
                },
                else => self.select = null,
            }
            return .none;
        }
        if (p) |b| {
            if (buttonAt(x, y) != b) return .none;
            return switch (b) {
                .previous => .close,
                .load => .load_game,
                else => .none,
            };
        }
        if (self.campaignAt(x, y)) |c| {
            self.select = c;
            self.selected = null;
            self.hover = null;
            self.hover_button = null;
        }
        return .none;
    }

    pub fn draw(self: *Single, u: *const ui.Ui, f: screen.Frame) void {
        const dt = f.dt;
        if (self.bitmap(.background)) |t| u.drawAt(t, 0, 0);
        for (0..4) |i| {
            const c: Campaign = @fromBackingInt(@intCast(i));
            const r = areas[i];
            if (!self.progress.unlocked(c)) {
                const gray: Bitmap = if (c == .klingon) .klingon_gray else .borg_gray;
                if (self.bitmap(gray)) |t| u.drawAt(t, r.x, r.y);
                continue;
            }
            // Video and glow run together, so a hover swaps them at the
            // same frame (the game's BinkGoto).
            if (self.video[i]) |*m| m.advance(dt, true);
            if (self.glow[i]) |*m| m.advance(dt, true);
            const shown = if (self.hover == c) (if (self.glow[i]) |*g| g else null) else null;
            const m = shown orelse (if (self.video[i]) |*v| v else continue);
            m.upload();
            u.drawAt(&m.texture, r.x, r.y);
        }
        if (self.hover) |c| {
            const i = @backingInt(c);
            if (self.symbol[i]) |*m| {
                m.advance(dt, false);
                m.upload();
                u.drawAt(&m.texture, symbol_at[0], symbol_at[1]);
            }
            self.hud.textCentered(u, 13, caption, .{ 1, 1, 1, 1 }, self.labels.get("single_player", names[i]));
        } else if (self.bitmap(.center)) |t| u.drawAt(t, center_at[0], center_at[1]);

        self.drawButton(u, .previous, previous_area, .left, self.labels.get("single_player", "previous_menu"));
        self.drawButton(u, .load, load_area, .right, self.labels.get("single_player", "load_game"));
        if (self.select) |c| self.drawSelect(u, c);
    }

    fn drawSelect(self: *Single, u: *const ui.Ui, c: Campaign) void {
        const ox = select_at[0];
        const oy = select_at[1];
        if (self.bitmap(.select_bg)) |t| u.drawAt(t, ox, oy);
        const black: [4]f32 = .{ 0, 0, 0, 1 };
        self.hud.text(u, 13, ox + 30, oy + 15, black, self.labels.get("mission_select", "title"));
        for (self.missions[@backingInt(c)], 0..) |name, k| {
            const r: ui.Rect = .{ .x = ox + field_x, .y = oy + field_y + @as(f32, @floatFromInt(k)) * field_step, .w = field_w, .h = field_h };
            if (!self.progress.open(c, k)) continue;
            const b: Bitmap = if (self.selected == k or self.hover_field == k) .field_on else .field;
            if (self.bitmap(b)) |t| u.drawAt(t, r.x, r.y);
            self.hud.textCentered(u, 11, r, black, self.labels.get("mission_select", name));
        }
        const shift = struct {
            fn f(r: ui.Rect) ui.Rect {
                return .{ .x = r.x + select_at[0], .y = r.y + select_at[1], .w = r.w, .h = r.h };
            }
        }.f;
        self.drawButton(u, .ok, shift(ok_area), .small_left, self.labels.get("mission_select", "ok_button"));
        self.drawButton(u, .cancel, shift(cancel_area), .small_right, self.labels.get("mission_select", "cancel_button"));
    }

    fn drawButton(self: *Single, u: *const ui.Ui, id: Button, r: ui.Rect, base: Bitmap, text: []const u8) void {
        const over = self.hover_button == id;
        const down = over and self.pressed == id;
        const b: Bitmap = @fromBackingInt(@intCast(@backingInt(base) + @as(u8, if (down) 2 else if (over) 1 else 0)));
        if (self.bitmap(b)) |t| u.draw(t, r, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        self.hud.textCentered(u, 13, r, button_text, text);
    }
};

fn openMovie(gpa: Allocator, io: Io, dir: Io.Dir, tables: *const armada.bink_tables.Tables, name: []const u8) ?Movie {
    // The movie keeps the file's bytes.
    const bytes = readAnyCase(gpa, io, dir, name) catch {
        std.debug.print("opensa2: missing bitmaps/single/{s}\n", .{name});
        return null;
    };
    return Movie.open(gpa, tables, bytes, "single") catch |err| {
        std.debug.print("opensa2: cannot play {s} ({t})\n", .{ name, err });
        gpa.free(bytes);
        return null;
    };
}

/// Loads bitmap `path` (under bitmaps/, any case), with magenta
/// (255, 0, 255) transparent, as the game's DrawTransparentBitmap.
pub fn loadKeyed(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8) ?ui.Texture {
    var sub = dir;
    var close = false;
    defer if (close) sub.close(io);
    var rest = path;
    while (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        const next = armada.files.openDir(io, sub, rest[0..slash]) catch return null;
        if (close) sub.close(io);
        sub = next;
        close = true;
        rest = rest[slash + 1 ..];
    }
    const bytes = readAnyCase(gpa, io, sub, rest) catch {
        std.debug.print("opensa2: missing bitmaps/{s}\n", .{path});
        return null;
    };
    defer gpa.free(bytes);
    var img = armada.bmp.decode(gpa, bytes) catch return null;
    defer img.deinit(gpa);
    var keyed = false;
    var i: usize = 0;
    while (i + 3 < img.pixels.len) : (i += 4) {
        if (img.pixels[i] == 255 and img.pixels[i + 1] == 0 and img.pixels[i + 2] == 255) {
            img.pixels[i + 3] = 0;
            keyed = true;
        }
    }
    if (keyed) img.has_alpha = true;
    return ui.makeTexture(img, "single");
}

fn readAnyCase(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) ![]u8 {
    const limit: Io.Limit = .limited(64 << 20);
    if (dir.readFileAlloc(io, name, gpa, limit)) |bytes| return bytes else |_| {}
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .file and std.ascii.eqlIgnoreCase(entry.name, name))
            return dir.readFileAlloc(io, entry.name, gpa, limit);
    }
    return error.FileNotFound;
}
