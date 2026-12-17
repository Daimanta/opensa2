//! The options screens of the main menu (the game's EscapeMenuDlgProc in
//! shell mode with GraphicsOptionsDlgProc, SoundSettingsDlgProc and
//! GameSettingsDlgProc), drawn from the install at run time: backgrounds
//! and buttons from bitmaps/, texts from label.map. Each page is a table
//! of widgets placed where the game places its controls (see
//! docs/re/shell.md).
//!
//! Sliders work like the game's ShellScrollBar: the 16-pixel ends step the
//! value by one, a click (or drag) on the bar sets it, and the value shows
//! as a 4-pixel blue line from the left end. Previous Menu (or Escape)
//! saves the settings and goes back.
//!
//! In a mission the same dialog is the in-game Options menu (Escape):
//! the settings, Load / Save Game, Restart and Abort Mission (each asked
//! again in a Yes/No box, do_yesNo), View Admiral's Log, Technology Tree,
//! Exit to Windows and Return to Game.

const std = @import("std");
const screen = @import("screen.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const armada = @import("armada");
const render = @import("render");
const ui = render.ui;
const Settings = armada.settings.Settings;

/// Our settings file, in opensa2's own folder (armada.userdata).
pub const settings_file = "opensa2.cfg";
/// Where earlier versions kept it, in the install: read once if ours is
/// missing.
const old_settings_path = "save/opensa2.cfg";

/// Pixel heights of the game font standing in for the shell's Windows
/// fonts: point size 20 (titles, headings), 16 (most labels) and the
/// default 14, which the game draws in a larger face.
const size_20 = 16;
const size_16 = 13;
const size_default = 16;
const button_size = 13;

/// The game's sButtonTextColor, LIGHT_COLOR (labels) and TITLE_COLOR.
const button_text: [4]f32 = .{ 0x9d.0 / 255.0, 0xa1.0 / 255.0, 0xa6.0 / 255.0, 1 };
const light_text: [4]f32 = .{ 1, 0xbf.0 / 255.0, 0, 1 };
const title_text: [4]f32 = .{ 1, 1, 1, 1 };
/// sColorDarkGrey: the text of a button that cannot be used.
const grey_text: [4]f32 = .{ 0x59.0 / 255.0, 0x59.0 / 255.0, 0x59.0 / 255.0, 1 };

const slider_w = 183;
const slider_h = 14;
const slider_end = 16;

pub const Page = enum { hub, escape, sound, game, graphics };

const Bitmap = enum {
    options_bg,
    sound_bg,
    medium,
    medium_over,
    medium_down,
    large_left,
    large_left_over,
    large_left_down,
    left,
    left_over,
    left_down,
    dlg2,
    dlg2_over,
    dlg2_down,
    slider,
    dlg2_bg,
};
const bitmap_paths = [_][]const u8{
    "Backgrounds/OptionsBG.bmp",
    "multiconnect/MULTIPLAYERCONNECTIONSCREEN.bmp",
    "SharedButtons/middleMedium.bmp",
    "SharedButtons/middleMedium_high.BMP",
    "SharedButtons/middleMediumH.bmp",
    "SharedButtons/Largeleft.bmp",
    "SharedButtons/Largeleft_high.BMP",
    "SharedButtons/LargeleftH.bmp",
    "SharedButtons/leftButton.bmp",
    "SharedButtons/leftButton_high.BMP",
    "SharedButtons/leftButtonH.bmp",
    "SharedButtons/dlg2Button.bmp",
    "SharedButtons/dlg2Button_high.BMP",
    "SharedButtons/dlg2ButtonH.bmp",
    "SharedButtons/sliders/slider.bmp",
    "Backgrounds/Dlg2ButtBG.bmp",
};

/// Number settings shown as sliders.
const Field = enum {
    music_volume,
    voice_volume,
    effects_volume,
    button_volume,
    game_speed,
    mouse_scroll,
    keyboard_scroll,
    mouse_hold,
    ai_cost_handicap,
    ai_build_handicap,
    gamma,
    selection_opacity,
    detail,
};

/// What a button does.
const Id = enum {
    graphics,
    sound,
    game,
    previous,
    channels,
    unit_speech,
    hardware_sound,
    difficulty,
    interface,
    hardware_vertex,
    bump_mapping,
    cinematic_window,
    async_cursor,
    // The in-game menu.
    load_game,
    save_game,
    restart,
    abort,
    stats,
    techtree,
    exit_windows,
    return_game,
    yes,
    no,
};

const Style = enum { medium, large_left, left, dlg2 };
const Align = enum { center, left, right };

const Widget = union(enum) {
    label: struct { key: []const u8, x: f32, y: f32, w: f32, h: f32, size: f32 = size_16, color: [4]f32 = light_text, @"align": Align = .center },
    slider: struct { field: Field, x: f32, y: f32 },
    button: struct { id: Id, x: f32, y: f32, w: f32, h: f32, style: Style },
    /// A drop-down list (display mode, driver); shown, not yet usable.
    box: struct { which: enum { mode, driver }, x: f32, y: f32 },
};

const Layout = struct {
    section: []const u8,
    background: Bitmap,
    title: struct { x: f32, y: f32 },
    widgets: []const Widget,
};

const previous_large: Widget = .{ .button = .{ .id = .previous, .x = 5, .y = 568, .w = 172, .h = 22, .style = .large_left } };

fn hubButton(id: Id, i: f32) Widget {
    // Three buttons spread over y 144..434: gap (290 - 90) / 4 = 50.
    return .{ .button = .{ .id = id, .x = 203, .y = 194 + i * 80, .w = 399, .h = 30, .style = .medium } };
}

const hub_widgets = [_]Widget{ hubButton(.graphics, 0), hubButton(.sound, 1), hubButton(.game, 2), previous_large };

/// EscapeMenuDlgProc in a single player mission: ten buttons share y
/// 72..508; the gap is (436 - 10 x 30) / 11 = 12.
fn escapeButton(id: Id, i: f32) Widget {
    return .{ .button = .{ .id = id, .x = 203, .y = 84 + i * 42, .w = 399, .h = 30, .style = .medium } };
}

const escape_widgets = [_]Widget{
    escapeButton(.graphics, 0),
    escapeButton(.sound, 1),
    escapeButton(.game, 2),
    escapeButton(.load_game, 3),
    escapeButton(.save_game, 4),
    escapeButton(.restart, 5),
    escapeButton(.abort, 6),
    escapeButton(.stats, 7),
    escapeButton(.techtree, 8),
    escapeButton(.exit_windows, 9),
    .{ .button = .{ .id = .return_game, .x = 5, .y = 568, .w = 172, .h = 22, .style = .large_left } },
};

/// The Yes/No box (YesNoDlgProc): Dlg2ButtBG.bmp, 380 x 190, in the
/// middle of the screen; "Warning:" at (45, 4), the question at (0, 21)
/// across 359, Yes at (26, 153) and No at (250, 153).
const popup: ui.Rect = .{ .x = 210, .y = 205, .w = 380, .h = 190 };
const popup_widgets = [_]Widget{
    .{ .button = .{ .id = .yes, .x = popup.x + 26, .y = popup.y + 153, .w = 106, .h = 29, .style = .dlg2 } },
    .{ .button = .{ .id = .no, .x = popup.x + 250, .y = popup.y + 153, .w = 106, .h = 29, .style = .dlg2 } },
};
pub const Question = enum { restart, abort };

const sound_widgets = [_]Widget{
    .{ .label = .{ .key = "music_volume", .x = 0, .y = 80, .w = 800, .h = 16 } },
    .{ .slider = .{ .field = .music_volume, .x = 308, .y = 104 } },
    .{ .label = .{ .key = "voice_volume", .x = 0, .y = 130, .w = 800, .h = 16 } },
    .{ .slider = .{ .field = .voice_volume, .x = 308, .y = 154 } },
    .{ .label = .{ .key = "effects_volume", .x = 0, .y = 180, .w = 800, .h = 16 } },
    .{ .slider = .{ .field = .effects_volume, .x = 308, .y = 204 } },
    .{ .label = .{ .key = "button_volume", .x = 0, .y = 230, .w = 800, .h = 16 } },
    .{ .slider = .{ .field = .button_volume, .x = 308, .y = 254 } },
    .{ .label = .{ .key = "sound_channels", .x = 0, .y = 300, .w = 800, .h = 28 } },
    .{ .button = .{ .id = .channels, .x = 200, .y = 328, .w = 399, .h = 30, .style = .medium } },
    .{ .label = .{ .key = "unit_speech", .x = 0, .y = 360, .w = 800, .h = 28 } },
    .{ .button = .{ .id = .unit_speech, .x = 200, .y = 388, .w = 399, .h = 30, .style = .medium } },
    .{ .label = .{ .key = "hardware", .x = 0, .y = 420, .w = 800, .h = 28 } },
    .{ .button = .{ .id = .hardware_sound, .x = 200, .y = 448, .w = 399, .h = 30, .style = .medium } },
    previous_large,
};

const game_widgets = [_]Widget{
    .{ .label = .{ .key = "game_speed", .x = 175, .y = 129, .w = 240, .h = 16 } },
    .{ .slider = .{ .field = .game_speed, .x = 208, .y = 159 } },
    .{ .label = .{ .key = "mouse_scroll_speed", .x = 175, .y = 179, .w = 240, .h = 16 } },
    .{ .slider = .{ .field = .mouse_scroll, .x = 208, .y = 209 } },
    .{ .label = .{ .key = "keyboard_scroll_speed", .x = 175, .y = 229, .w = 240, .h = 16 } },
    .{ .slider = .{ .field = .keyboard_scroll, .x = 208, .y = 259 } },
    .{ .label = .{ .key = "mouse_hold_level", .x = 175, .y = 279, .w = 240, .h = 16, .size = size_default } },
    .{ .slider = .{ .field = .mouse_hold, .x = 208, .y = 309 } },
    .{ .label = .{ .key = "ai_cost_handicap", .x = 208, .y = 329, .w = 183, .h = 16, .size = size_default } },
    .{ .label = .{ .key = "hard", .x = 173, .y = 339, .w = 253, .h = 16, .size = size_default, .@"align" = .left } },
    .{ .label = .{ .key = "easy", .x = 173, .y = 339, .w = 253, .h = 16, .size = size_default, .@"align" = .right } },
    .{ .slider = .{ .field = .ai_cost_handicap, .x = 208, .y = 359 } },
    .{ .label = .{ .key = "ai_build_handicap", .x = 208, .y = 379, .w = 183, .h = 16, .size = size_default } },
    .{ .label = .{ .key = "hard", .x = 173, .y = 389, .w = 253, .h = 16, .size = size_default, .@"align" = .left } },
    .{ .label = .{ .key = "easy", .x = 173, .y = 389, .w = 253, .h = 16, .size = size_default, .@"align" = .right } },
    .{ .slider = .{ .field = .ai_build_handicap, .x = 208, .y = 409 } },
    .{ .label = .{ .key = "game_difficulty", .x = 475, .y = 130, .w = 170, .h = 28 } },
    .{ .button = .{ .id = .difficulty, .x = 500, .y = 160, .w = 106, .h = 29, .style = .dlg2 } },
    .{ .label = .{ .key = "interface_mode", .x = 475, .y = 200, .w = 170, .h = 28 } },
    .{ .button = .{ .id = .interface, .x = 500, .y = 230, .w = 106, .h = 29, .style = .dlg2 } },
    .{ .button = .{ .id = .previous, .x = 5, .y = 568, .w = 150, .h = 22, .style = .left } },
};

const graphics_widgets = [_]Widget{
    .{ .label = .{ .key = "display_settings", .x = 160, .y = 124, .w = 260, .h = 20, .size = size_20 } },
    .{ .label = .{ .key = "display_mode", .x = 160, .y = 160, .w = 260, .h = 16 } },
    .{ .box = .{ .which = .mode, .x = 90, .y = 176 } },
    .{ .label = .{ .key = "display_driver", .x = 160, .y = 210, .w = 260, .h = 16 } },
    .{ .box = .{ .which = .driver, .x = 90, .y = 226 } },
    .{ .label = .{ .key = "gamma_label", .x = 160, .y = 260, .w = 260, .h = 16 } },
    .{ .slider = .{ .field = .gamma, .x = 199, .y = 276 } },
    .{ .label = .{ .key = "selection_opacity_label", .x = 160, .y = 324, .w = 260, .h = 16 } },
    .{ .slider = .{ .field = .selection_opacity, .x = 199, .y = 340 } },
    .{ .label = .{ .key = "performance_settings", .x = 440, .y = 124, .w = 260, .h = 20, .size = size_20 } },
    .{ .label = .{ .key = "hardware_vertex_processing", .x = 440, .y = 160, .w = 260, .h = 16 } },
    .{ .button = .{ .id = .hardware_vertex, .x = 517, .y = 176, .w = 106, .h = 29, .style = .dlg2 } },
    .{ .label = .{ .key = "bump_mapping", .x = 440, .y = 210, .w = 260, .h = 16 } },
    .{ .button = .{ .id = .bump_mapping, .x = 517, .y = 226, .w = 106, .h = 29, .style = .dlg2 } },
    .{ .label = .{ .key = "cinematic_window", .x = 440, .y = 260, .w = 260, .h = 16 } },
    .{ .button = .{ .id = .cinematic_window, .x = 517, .y = 276, .w = 106, .h = 29, .style = .dlg2 } },
    .{ .label = .{ .key = "asynchronous_cursor", .x = 440, .y = 310, .w = 260, .h = 16 } },
    .{ .button = .{ .id = .async_cursor, .x = 517, .y = 326, .w = 106, .h = 29, .style = .dlg2 } },
    .{ .label = .{ .key = "ship_detail", .x = 440, .y = 360, .w = 260, .h = 16 } },
    .{ .slider = .{ .field = .detail, .x = 479, .y = 376 } },
    previous_large,
};

fn layoutOf(page: Page) Layout {
    return switch (page) {
        .hub => .{ .section = "escape_menu", .background = .options_bg, .title = .{ .x = 366, .y = 47 }, .widgets = &hub_widgets },
        .escape => .{ .section = "escape_menu", .background = .options_bg, .title = .{ .x = 366, .y = 47 }, .widgets = &escape_widgets },
        .sound => .{ .section = "sound_settings", .background = .sound_bg, .title = .{ .x = 145, .y = 46 }, .widgets = &sound_widgets },
        .game => .{ .section = "game_settings", .background = .options_bg, .title = .{ .x = 145, .y = 46 }, .widgets = &game_widgets },
        .graphics => .{ .section = "graphics_settings", .background = .options_bg, .title = .{ .x = 145, .y = 46 }, .widgets = &graphics_widgets },
    };
}

/// What the caller should do after an event.
pub const Result = enum {
    none,
    close,
    // The in-game menu.
    resume_game,
    restart,
    abort,
    admirals_log,
    exit_windows,
    load_game,
    save_game,
    techtree,
};

pub const Options = struct {
    gpa: Allocator,
    io: Io,
    install_dir: Io.Dir,
    user: *const armada.userdata.UserData,
    arena: std.heap.ArenaAllocator,
    index: armada.textures.TextureIndex,
    hud: render.hud.Hud,
    labels: armada.labelmap.LabelMap = .{},
    bitmaps: [bitmap_paths.len]?ui.Texture = @splat(null),
    page: Page = .hub,
    settings: Settings = .{},
    audio: ?*render.audio.Audio = null,
    hover: ?Id = null,
    pressed: ?Id = null,
    /// The slider being dragged.
    dragging: ?Field = null,
    /// The window size, for the display mode box.
    window: [2]u32 = .{ 800, 600 },
    /// Opened in a mission: the in-game menu instead of the main menu's.
    in_game: bool = false,
    /// The Yes/No box asking about this.
    question: ?Question = null,
    /// The in-game menu's Save Game works (SaveGameEnabled); else it shows
    /// Save Not Allowed, greyed.
    can_save: bool = false,

    /// Loads everything; the caller keeps the result at a fixed address.
    pub fn init(self: *Options, gpa: Allocator, io: Io, install_dir: Io.Dir, user: *const armada.userdata.UserData, audio: ?*render.audio.Audio) !void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .install_dir = install_dir,
            .user = user,
            .arena = .init(gpa),
            .index = try armada.textures.TextureIndex.open(gpa, io, install_dir),
            .hud = undefined,
            .audio = audio,
        };
        errdefer {
            self.index.deinit(io);
            self.arena.deinit();
        }
        self.hud = try render.hud.Hud.init(gpa, io, install_dir, &self.index, "federation");
        const a = self.arena.allocator();
        if (install_dir.readFileAlloc(io, "label.map", a, .limited(4 * 1024 * 1024))) |src| {
            self.labels = try armada.labelmap.parse(a, src);
        } else |err| std.debug.print("opensa2: no label.map ({t})\n", .{err});
        self.settings = load(io, user, install_dir, a);
        var bitmaps = armada.files.openDir(io, install_dir, "bitmaps") catch |err| {
            std.debug.print("opensa2: no bitmaps folder ({t})\n", .{err});
            return;
        };
        defer bitmaps.close(io);
        for (bitmap_paths, 0..) |path, i| self.bitmaps[i] = loadKeyed(gpa, io, bitmaps, path);
    }

    pub fn deinit(self: *Options) void {
        for (&self.bitmaps) |*b| if (b.*) |t| t.deinit();
        self.hud.deinit();
        self.index.deinit(self.io);
        self.arena.deinit();
    }

    fn bitmap(self: *Options, b: Bitmap) ?*const ui.Texture {
        if (self.bitmaps[@backingInt(b)]) |*t| return t;
        return null;
    }

    /// Opens the in-game menu (Escape in a mission).
    pub fn openInGame(self: *Options) void {
        self.in_game = true;
        self.open(.escape);
    }

    fn widgets(self: *const Options) []const Widget {
        if (self.question != null) return &popup_widgets;
        return layoutOf(self.page).widgets;
    }

    fn buttonAt(self: *const Options, x: f32, y: f32) ?Id {
        for (self.widgets()) |w| switch (w) {
            // Save Not Allowed is drawn but does nothing.
            .button => |b| if ((b.id != .save_game or self.can_save) and (ui.Rect{ .x = b.x, .y = b.y, .w = b.w, .h = b.h }).contains(x, y)) return b.id,
            else => {},
        };
        return null;
    }

    fn sliderAt(self: *const Options, x: f32, y: f32) ?struct { Field, f32 } {
        for (self.widgets()) |w| switch (w) {
            .slider => |s| if ((ui.Rect{ .x = s.x, .y = s.y, .w = slider_w, .h = slider_h }).contains(x, y)) return .{ s.field, s.x },
            else => {},
        };
        return null;
    }

    fn sliderX(self: *const Options, field: Field) f32 {
        for (self.widgets()) |w| switch (w) {
            .slider => |s| if (s.field == field) return s.x,
            else => {},
        };
        return 0;
    }

    fn playButton(self: *Options, name: []const u8) void {
        if (self.audio) |a| a.playTagged(name, Settings.gain(self.settings.button_volume), 0, -1);
    }

    /// Pointer moved to virtual (x, y).
    pub fn mouseMove(self: *Options, x: f32, y: f32) void {
        if (self.dragging) |f| {
            self.setSlider(f, self.sliderX(f), x, true);
            return;
        }
        const was = self.hover;
        self.hover = self.buttonAt(x, y);
        // ShellButtons play their roll-over sound on entering.
        if (self.hover) |h| if (was != h) self.playButton("cornron.wav");
    }

    pub fn mouseDown(self: *Options, x: f32, y: f32) void {
        if (self.sliderAt(x, y)) |s| {
            self.setSlider(s[0], s[1], x, false);
            // Only a press on the bar drags; the ends step once (a drag
            // from an end would read the end as position 0 or the top).
            if (x >= s[1] + slider_end and x < s[1] + slider_w - slider_end) self.dragging = s[0];
            return;
        }
        self.pressed = self.buttonAt(x, y) orelse return;
        self.playButton("cornrclk.wav");
    }

    pub fn mouseUp(self: *Options, x: f32, y: f32) Result {
        self.dragging = null;
        const p = self.pressed orelse return .none;
        self.pressed = null;
        if (self.buttonAt(x, y) != p) return .none;
        return self.activate(p);
    }

    /// Escape: as Previous Menu, Return to Game or No.
    /// Escape: back.
    pub fn keyDown(self: *Options, k: screen.Key) Result {
        return if (k.code == .escape and !k.repeat) self.back() else .none;
    }

    pub fn back(self: *Options) Result {
        if (self.question != null) return self.activate(.no);
        if (self.page == .escape) return self.activate(.return_game);
        return self.activate(.previous);
    }

    fn ask(self: *Options, q: Question) void {
        self.question = q;
        self.hover = null;
        self.pressed = null;
    }

    fn open(self: *Options, page: Page) void {
        self.page = page;
        self.hover = null;
        self.dragging = null;
    }

    fn activate(self: *Options, id: Id) Result {
        const s = &self.settings;
        switch (id) {
            .previous => {
                self.save();
                if (self.page == .hub) return .close;
                self.open(if (self.in_game) .escape else .hub);
            },
            .return_game => {
                self.save();
                return .resume_game;
            },
            .load_game => return .load_game,
            .save_game => return .save_game,
            .techtree => return .techtree,
            .stats => return .admirals_log,
            .exit_windows => return .exit_windows,
            .restart => self.ask(.restart),
            .abort => self.ask(.abort),
            .yes => {
                const q = self.question orelse return .none;
                self.question = null;
                self.save();
                return switch (q) {
                    .restart => .restart,
                    .abort => .abort,
                };
            },
            .no => self.question = null,
            .graphics => self.open(.graphics),
            .sound => self.open(.sound),
            .game => self.open(.game),
            .channels => s.sound_channels = Settings.nextChannels(s.sound_channels),
            .unit_speech => s.unit_speech = !s.unit_speech,
            .hardware_sound => s.hardware_sound = !s.hardware_sound,
            // Easy, medium, hard, hardcore, then easy again.
            .difficulty => s.difficulty = (s.difficulty + 1) % 4,
            .interface => s.left_click = !s.left_click,
            .hardware_vertex => s.hardware_vertex = !s.hardware_vertex,
            .bump_mapping => s.bump_mapping = !s.bump_mapping,
            .cinematic_window => s.cinematic_window = !s.cinematic_window,
            .async_cursor => s.async_cursor = !s.async_cursor,
        }
        return .none;
    }

    fn fieldPtr(self: *Options, f: Field) *u8 {
        return switch (f) {
            inline else => |tag| &@field(self.settings, @tagName(tag)),
        };
    }

    fn fieldRange(f: Field) [2]u8 {
        return switch (f) {
            inline else => |tag| Settings.range(@tagName(tag)),
        };
    }

    /// The ShellScrollBar click: ends step by one, the bar sets the value
    /// from the position (dragging only sets).
    fn setSlider(self: *Options, f: Field, sx: f32, x: f32, drag: bool) void {
        const v = self.fieldPtr(f);
        const r = fieldRange(f);
        const left = sx + slider_end;
        const right = sx + slider_w - slider_end;
        if (!drag and x < left) {
            v.* = @max(v.* -| 1, r[0]);
        } else if (!drag and x >= right) {
            v.* = @min(v.* + 1, r[1]);
        } else {
            const frac = std.math.clamp((x - left) / (right - left + 1), 0, 1);
            v.* = r[0] + @as(u8, @intFromFloat(frac * @as(f32, @floatFromInt(r[1] - r[0]))));
        }
        apply(self.settings, self.audio);
    }

    fn label(self: *const Options, section: []const u8, key: []const u8) []const u8 {
        return self.labels.get(section, key);
    }

    /// Draws the page; `window` is the window size in pixels.
    pub fn draw(self: *Options, u: *const ui.Ui, f: screen.Frame) void {
        self.window = .{ @intFromFloat(f.w), @intFromFloat(f.h) };
        const lay = layoutOf(self.page);
        if (self.bitmap(lay.background)) |t| u.drawAt(t, 0, 0);
        self.hud.text(u, size_20, lay.title.x, lay.title.y, title_text, self.label(lay.section, "title"));
        for (lay.widgets) |w| switch (w) {
            .label => |l| self.drawLabel(u, lay.section, l.key, .{ .x = l.x, .y = l.y, .w = l.w, .h = l.h }, l.size, l.color, l.@"align"),
            .slider => |s| self.drawSlider(u, s.field, s.x, s.y),
            .button => |b| self.drawButton(u, lay.section, b.id, .{ .x = b.x, .y = b.y, .w = b.w, .h = b.h }, b.style),
            .box => |b| self.drawBox(u, b.which, b.x, b.y),
        };
        if (self.question) |q| self.drawQuestion(u, q);
    }

    fn drawQuestion(self: *Options, u: *const ui.Ui, q: Question) void {
        const section = switch (q) {
            .restart => "restart_mission_popup",
            .abort => "abort_mission_popup",
        };
        if (self.bitmap(.dlg2_bg)) |t| u.draw(t, popup, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        // "Warning:" is a TextLabel at (45, 4), 156 x 10, centred.
        self.hud.textCentered(u, size_16, .{ .x = popup.x + 45, .y = popup.y + 4, .w = 156, .h = 10 }, title_text, self.label(section, "warning"));
        self.drawWrapped(u, .{ .x = popup.x, .y = popup.y + 21, .w = 359, .h = 64 }, self.label(section, "message"));
        for (popup_widgets) |w| switch (w) {
            .button => |b| self.drawButton(u, section, b.id, .{ .x = b.x, .y = b.y, .w = b.w, .h = b.h }, b.style),
            else => {},
        };
    }

    /// Centred, word-wrapped white text in `r` (DT_CENTER | DT_WORDBREAK).
    fn drawWrapped(self: *Options, u: *const ui.Ui, r: ui.Rect, text: []const u8) void {
        // The label is centred both ways in its box (TextLabel's default
        // format 0x2125: DT_CENTER | DT_VCENTER | DT_SINGLELINE); text too
        // wide for one line wraps, the lines still centred as a block.
        const step = size_16 + 4;
        var lines: f32 = 0;
        var y = r.y;
        for (0..2) |pass| {
            if (pass == 1) y = r.y + @max((r.h - (lines * step - 4)) / 2, 0);
            var rest = std.mem.trim(u8, text, " ");
            while (rest.len > 0) {
                var end: usize = 0;
                var i: usize = 0;
                while (i <= rest.len) : (i += 1) {
                    if (i == rest.len or rest[i] == ' ') {
                        if (end > 0 and self.hud.textWidth(size_16, rest[0..i]) > r.w) break;
                        end = i;
                    }
                }
                if (end == 0) end = rest.len;
                const line = rest[0..end];
                if (pass == 0) {
                    lines += 1;
                } else {
                    self.hud.text(u, size_16, r.x + (r.w - self.hud.textWidth(size_16, line)) / 2, y, title_text, line);
                    y += step;
                }
                rest = std.mem.trimStart(u8, rest[end..], " ");
            }
        }
    }

    fn drawLabel(self: *Options, u: *const ui.Ui, section: []const u8, key: []const u8, r: ui.Rect, size: f32, color: [4]f32, a: Align) void {
        const text = self.label(section, key);
        const tw = self.hud.textWidth(size, text);
        const x = switch (a) {
            .center => r.x + (r.w - tw) / 2,
            .left => r.x,
            .right => r.x + r.w - tw,
        };
        self.hud.text(u, size, x, r.y + (r.h - size) / 2, color, text);
    }

    fn drawSlider(self: *Options, u: *const ui.Ui, f: Field, x: f32, y: f32) void {
        if (self.bitmap(.slider)) |t| u.drawAt(t, x, y);
        const r = fieldRange(f);
        const v = self.fieldPtr(f).*;
        const frac = @as(f32, @floatFromInt(v - r[0])) / @as(f32, @floatFromInt(r[1] - r[0]));
        const len = frac * (slider_w - 2 * slider_end);
        if (len > 0) u.draw(&self.hud.white, .{ .x = x + slider_end, .y = y + slider_h / 2 - 2, .w = len, .h = 4 }, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .{ 0, 0, 1, 1 });
    }

    fn drawButton(self: *Options, u: *const ui.Ui, section: []const u8, id: Id, r: ui.Rect, style: Style) void {
        const over = self.hover == id;
        const down = over and self.pressed == id;
        const base: u8 = switch (style) {
            .medium => @backingInt(Bitmap.medium),
            .large_left => @backingInt(Bitmap.large_left),
            .left => @backingInt(Bitmap.left),
            .dlg2 => @backingInt(Bitmap.dlg2),
        };
        const b: Bitmap = @fromBackingInt(@intCast(base + @as(u8, if (down) 2 else if (over) 1 else 0)));
        // Save Not Allowed keeps its normal bitmap and greys its text.
        const greyed = id == .save_game and !self.can_save;
        const shown: Bitmap = if (greyed) .medium else b;
        if (self.bitmap(shown)) |t| u.draw(t, r, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        const s = self.settings;
        var nb: [8]u8 = undefined;
        const on_off = struct {
            fn f(o: *Options, sec: []const u8, v: bool) []const u8 {
                return o.label(sec, if (v) "on" else "off");
            }
        }.f;
        const difficulties = [_][]const u8{ "easy", "medium", "hard", "hardcore" };
        const text = switch (id) {
            .graphics => self.label("escape_menu", "graphics"),
            .sound => self.label("escape_menu", "sound"),
            .game => self.label("escape_menu", "game"),
            .previous => switch (self.page) {
                .hub, .escape, .graphics => self.label("graphics_settings", "previous"),
                .sound => self.label("sound_settings", "previous_menu"),
                .game => self.label("game_settings", "previous"),
            },
            .channels => std.fmt.bufPrint(&nb, "{d}", .{s.sound_channels}) catch "",
            .unit_speech => on_off(self, section, s.unit_speech),
            .hardware_sound => on_off(self, section, s.hardware_sound),
            .difficulty => self.label(section, difficulties[@min(s.difficulty, 3)]),
            .interface => self.label(section, if (s.left_click) "left_click" else "right_click"),
            .hardware_vertex => on_off(self, section, s.hardware_vertex),
            .bump_mapping => on_off(self, section, s.bump_mapping),
            .cinematic_window => on_off(self, section, s.cinematic_window),
            .async_cursor => on_off(self, section, s.async_cursor),
            .load_game => self.label("escape_menu", "load_game"),
            .save_game => self.label("escape_menu", if (self.can_save) "save_game" else "no_save_game"),
            .restart => self.label("escape_menu", "restart_mission"),
            .abort => self.label("escape_menu", "abort"),
            .stats => self.label("escape_menu", "stats"),
            .techtree => self.label("escape_menu", "techtree"),
            .exit_windows => self.label("escape_menu", "exit_to_windows"),
            .return_game => self.label("escape_menu", "return"),
            .yes => self.label(section, "ok_button"),
            .no => self.label(section, "cancel_button"),
        };
        self.hud.textCentered(u, button_size, r, if (greyed) grey_text else button_text, text);
    }

    fn drawBox(self: *Options, u: *const ui.Ui, which: @FieldType(@FieldType(Widget, "box"), "which"), x: f32, y: f32) void {
        const r: ui.Rect = .{ .x = x, .y = y, .w = 399, .h = 30 };
        if (self.bitmap(.medium)) |t| u.draw(t, r, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        var nb: [32]u8 = undefined;
        const text = switch (which) {
            .mode => std.fmt.bufPrint(&nb, "{d}x{d}x32", .{ self.window[0], self.window[1] }) catch "",
            .driver => "Primary Display Driver",
        };
        self.hud.textCentered(u, 10, r, button_text, text);
    }

    fn save(self: *Options) void {
        var buf: [1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        self.settings.format(&w) catch return;
        self.user.write(self.io, settings_file, w.buffered()) catch |err|
            std.debug.print("opensa2: cannot save {s} in {s} ({t})\n", .{ settings_file, self.user.path, err });
    }
};

/// Our saved settings, or the defaults.
pub fn load(io: Io, user: *const armada.userdata.UserData, install_dir: Io.Dir, a: Allocator) Settings {
    const src = user.read(io, a, settings_file, 64 * 1024) orelse
        install_dir.readFileAlloc(io, old_settings_path, a, .limited(64 * 1024)) catch return .{};
    return Settings.parse(src);
}

/// Sets the mixer's volumes from `s`.
pub fn apply(s: Settings, audio: ?*render.audio.Audio) void {
    const a = audio orelse return;
    a.music_scale = Settings.gain(s.music_volume);
    a.effects_volume = Settings.gain(s.effects_volume);
    a.voice_volume = Settings.gain(s.voice_volume);
}

/// Loads bitmap `path` (under bitmaps/, any case), with magenta
/// (255, 0, 255) transparent, as the game's DrawTransparentBitmap.
pub fn loadKeyed(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8) ?ui.Texture {
    var sub = dir;
    var close = false;
    defer if (close) sub.close(io);
    var rest = path;
    while (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        const next = armada.files.openDir(io, sub, rest[0..slash]) catch return missing(path);
        if (close) sub.close(io);
        sub = next;
        close = true;
        rest = rest[slash + 1 ..];
    }
    const bytes = readAnyCase(gpa, io, sub, rest) catch return missing(path);
    defer gpa.free(bytes);
    var img = armada.bmp.decode(gpa, bytes) catch return missing(path);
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
    return ui.makeTexture(img, "options");
}

fn missing(path: []const u8) ?ui.Texture {
    std.debug.print("opensa2: missing bitmaps/{s}\n", .{path});
    return null;
}

fn readAnyCase(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) ![]u8 {
    const limit: Io.Limit = .limited(16 << 20);
    if (dir.readFileAlloc(io, name, gpa, limit)) |bytes| return bytes else |_| {}
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .file and std.ascii.eqlIgnoreCase(entry.name, name))
            return dir.readFileAlloc(io, entry.name, gpa, limit);
    }
    return error.FileNotFound;
}
