//! The Instant Action game setup screen (do_multiplayerSetup 0x5c2240,
//! MultiplayerSetupDlgProc 0x5c2270, without a network), with its map
//! select window (MapSelectDlgProc 0x5b81e0) and its Advanced window
//! (MultiplayerAdvancedOptionsDlgProc 0x5ba900), drawn from the install
//! at run time. Places and sizes are the game's own (docs/re/shell.md,
//! "Instant action setup").
//!
//! The setup is kept in `Config`; opensa2 turns it into a skirmish when
//! LAUNCH is pressed. Most of the game options are kept but do not change
//! the game yet.

const std = @import("std");
const screen = @import("screen.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const armada = @import("armada");
const render = @import("render");
const ui = render.ui;
const options_mod = @import("options.zig");

const title_size = 18;
const header_size = 16;
const text_size = 13;
const combo_size = 12;
const footer_size = 15;

/// TITLE_COLOR, LIGHT_COLOR (orange, the column headers and map texts)
/// and sButtonTextColor.
const white: [4]f32 = .{ 1, 1, 1, 1 };
const light: [4]f32 = .{ 1, 0xbf.0 / 255.0, 0, 1 };
const button_text: [4]f32 = .{ 0x9d.0 / 255.0, 0xa1.0 / 255.0, 0xa6.0 / 255.0, 1 };
/// The local player's name in its slot.
const own_name: [4]f32 = .{ 1, 0.1, 0.1, 1 };

pub const slots = 8;
/// Races in the Side lists, by their ODFs' instantActionSlot (0..5), then
/// Random.
pub const races = [_][]const u8{ "federation", "borg", "romulan", "klingon", "cardassian", "species8472" };
const race_odfs = [_][]const u8{ "fed", "borg", "rom", "kling", "card", "species8472" };
pub const random_race = races.len;
/// The last entry of the Teams lists.
pub const observer = 8;

/// Slot types: the original's computer players, then ours (OpenSA2
/// computer players, which depart from the original where it stalls;
/// docs/re/ai.md).
pub const Kind = enum(u8) {
    player,
    empty,
    easy,
    medium,
    hard,
    opensa2_easy,
    opensa2_medium,
    opensa2_hard,

    /// The game's slot type (3 easy, 4 medium, 5 hard).
    pub fn difficulty(k: Kind) u8 {
        return switch (k) {
            .easy, .opensa2_easy => 3,
            .hard, .opensa2_hard => 5,
            else => 4,
        };
    }

    pub fn opensa2(k: Kind) bool {
        return k == .opensa2_easy or k == .opensa2_medium or k == .opensa2_hard;
    }
};

/// The name list's order.
const kinds = [_]Kind{ .empty, .easy, .medium, .hard, .opensa2_easy, .opensa2_medium, .opensa2_hard };

pub const Slot = struct {
    kind: Kind = .empty,
    /// Index in `races`, or `random_race`.
    race: u8 = random_race,
    /// Team 1..8 as 0..7 (players on one team are allies), or `observer`.
    team: u8 = 0,
    /// TeamColor index (1 white .. 8 brown); 0 for an empty slot.
    colour: u8 = 0,
};

/// What the screen sets up. Saved with Save Settings.
pub const Config = struct {
    slots: [slots]Slot = default_slots,
    /// The map picture is shown (the button reads "Minimap Hidden" in
    /// both states, as the game's does).
    show_minimap: bool = false,
    /// shroud_fog_on_on, off_on, on_off, off_off.
    shroud: u8 = 0,
    /// The button names the current mode (seen in the game): random
    /// placement reads "Random Placement" (`fixed_placement_on`), fixed
    /// placement, with the start spots shown, "Fixed Placement"
    /// (`fixed_placement_off`).
    random_placement: bool = true,
    /// show_all, show_available, show_allies.
    spot_display: u8 = 0,
    /// Fixed placement: the start spot (Camera_N) the player picked on the
    /// map, 0 for none.
    start: u8 = 0,
    /// sr_normal, sr_lots, sr_unlimited.
    resources: u8 = 0,
    // The Advanced window.
    warp: bool = true,
    /// An entry of RTS_CFG.h's MP_OFFICER_LIMIT list, in its order.
    officers: u8 = 0,
    /// tech_level_zero .. tech_level_five.
    tech: u8 = 0,
    infinite_resources: bool = false,
    trek_physics: bool = false,
    instant_trade: bool = false,
    give_units: bool = true,
    ferengi: bool = true,
    random_map: bool = false,
    /// timed_peace_one .. three.
    peace: u8 = 0,
    auto_special: bool = true,
    mothers_move: bool = true,
    /// Slider positions: damage 1..39 and build time 1..59 (× 0.05),
    /// unit cost 1..40 (× 0.05), game speed 1..6, map depth 0..2, the AI
    /// handicaps 0..20 (× 0.1).
    damage: u8 = 20,
    build_time: u8 = 20,
    game_speed: u8 = 3,
    depth: u8 = 1,
    ai_build: u8 = 10,
    ai_cost: u8 = 10,
    unit_cost: u8 = 20,
};

const default_slots = blk: {
    var s: [slots]Slot = @splat(.{});
    s[0] = .{ .kind = .player, .team = 0, .colour = 6 };
    s[1] = .{ .kind = .medium, .team = 1, .colour = 2 };
    break :blk s;
};

pub const Result = enum { none, back, launch, load_game };

const Bitmap = enum {
    background,
    mapback,
    oppo,
    oppo_over,
    oppo_down,
    oppo_glow,
    oppo_back,
    race,
    race_over,
    race_down,
    race_glow,
    race_back,
    team,
    team_over,
    team_down,
    team_glow,
    team_back,
    mapbutt,
    mapbutt_over,
    mapbutt_down,
    opt,
    opt_over,
    opt_down,
    center,
    center_over,
    center_down,
    left,
    left_over,
    left_down,
    right,
    right_over,
    right_down,
    small_left,
    small_left_over,
    small_left_down,
    small_right,
    small_right_over,
    small_right_down,
    map_select_bg,
    scroll_up,
    scroll_up_over,
    scroll_down,
    scroll_down_over,
    scroll_bar,
    scroll_tab,
    advanced_bg,
    adv_left,
    adv_left_over,
    adv_left_down,
    adv_right,
    adv_right_over,
    adv_right_down,
    slider,
};
const bitmap_paths = [_][]const u8{
    "multisetup/instactionbkg.bmp",
    "multiset/mapback.bmp",
    "multisetup/buttons/opponentbutts/oppobuttnorm.bmp",
    "multisetup/buttons/opponentbutts/oppobuttnorm_high.BMP",
    "multisetup/buttons/opponentbutts/oppobutthilit.bmp",
    "multisetup/buttons/opponentbutts/oppoglow.bmp",
    "multisetup/buttons/opponentbutts/oppoback.bmp",
    "multisetup/buttons/opponentbutts/racebuttnorm.bmp",
    "multisetup/buttons/opponentbutts/racebuttnorm_high.BMP",
    "multisetup/buttons/opponentbutts/racebutthilit.bmp",
    "multisetup/buttons/opponentbutts/raceglow.bmp",
    "multisetup/buttons/opponentbutts/raceback.bmp",
    "multisetup/buttons/opponentbutts/teambuttnorm.bmp",
    "multisetup/buttons/opponentbutts/teambuttnorm_high.BMP",
    "multisetup/buttons/opponentbutts/teambutthilit.bmp",
    "multisetup/buttons/opponentbutts/teamglow.bmp",
    "multisetup/buttons/opponentbutts/teamback.bmp",
    "multisetup/buttons/mapbuttsnorm.bmp",
    "multisetup/buttons/mapbuttsnorm_high.bmp",
    "multisetup/buttons/mapbuttshilit.bmp",
    "multisetup/buttons/optbuttnorm.bmp",
    "multisetup/buttons/optbuttnorm_high.bmp",
    "multisetup/buttons/optbutthilit.bmp",
    "SharedButtons/largecenter.bmp",
    "SharedButtons/largecenter_high.BMP",
    "SharedButtons/largecenterH.bmp",
    "SharedButtons/Largeleft.bmp",
    "SharedButtons/Largeleft_high.BMP",
    "SharedButtons/LargeleftH.bmp",
    "SharedButtons/largeright.bmp",
    "SharedButtons/largeright_high.BMP",
    "SharedButtons/largerightH.bmp",
    "SharedButtons/smallleft.bmp",
    "SharedButtons/smallleft_high.BMP",
    "SharedButtons/smallleftH.bmp",
    "SharedButtons/smallright.bmp",
    "SharedButtons/smallright_high.bmp",
    "SharedButtons/smallrightH.bmp",
    "multisetup/mapselect/mapselectbkg.bmp",
    "SharedButtons/scrollbars/medscrtabtop.bmp",
    "SharedButtons/scrollbars/medscrtabtop_high.BMP",
    "SharedButtons/scrollbars/medscrtabbott.bmp",
    "SharedButtons/scrollbars/medscrtabbott_high.BMP",
    "SharedButtons/scrollbars/medscrollbar.bmp",
    "SharedButtons/scrollbars/medscrollslider.bmp",
    "multisetup/advanced/ADVANCEbkg.bmp",
    "multisetup/advanced/ADVtextbuttnorm.bmp",
    "multisetup/advanced/ADVtextbuttnorm_high.bmp",
    "multisetup/advanced/ADVtextbutthilit.bmp",
    "multisetup/advanced/ADVtextbuttnormR.bmp",
    "multisetup/advanced/ADVtextbuttnormR_high.bmp",
    "multisetup/advanced/ADVtextbutthilitR.bmp",
    "SharedButtons/sliders/slider.bmp",
};

// ------------------------------------------------------------ layout

const title_rect: ui.Rect = .{ .x = 345, .y = 6, .w = 178, .h = 20 };
/// Player rows: y 88 + 20k; the Comm square, name, Side and Teams lists.
const row_y0 = 88;
const row_step = 20;
const comm_x = 30;
const name_x = 51;
const name_w = 146;
const race_x = 203;
const race_w = 86;
const team_x = 375;
const team_w = 62;
const combo_h = 16;
/// Entries of an open list.
const item_h = 14;
/// The Random button and the colour buttons (TeamColor 1..8) beside it.
const random_rect: ui.Rect = .{ .x = 49, .y = 276, .w = 172, .h = 22 };
const colour_x0 = 273;
/// Ours: the computer handicap note, under Random.
const handicap_x = 51;
const handicap_y = 310;
const handicap_step = 16;
const colour_y = 276;
/// The map: name, players, game type, preview.
const map_name_at: [2]f32 = .{ 496, 54 };
const map_players_at: [2]f32 = .{ 496, 70 };
const map_type_at: [2]f32 = .{ 496, 102 };
const preview_at: [2]f32 = .{ 623, 129 };

const Toggle = enum { select_map, minimap, shroud, placement, resources, spot_display };
/// The start location display (GameSetup::setStartLocationDisplay), shown
/// with fixed placement only.
const spot_display_keys = [_][]const u8{ "show_all", "show_available", "show_allies" };
fn toggleRect(t: Toggle) ui.Rect {
    return switch (t) {
        .select_map => .{ .x = 496, .y = 135, .w = 114, .h = 22 },
        .minimap => .{ .x = 496, .y = 160, .w = 114, .h = 22 },
        .shroud => .{ .x = 496, .y = 185, .w = 163, .h = 22 },
        .placement => .{ .x = 496, .y = 210, .w = 114, .h = 22 },
        .resources => .{ .x = 399, .y = 351, .w = 163, .h = 22 },
        .spot_display => .{ .x = 496, .y = 235, .w = 114, .h = 22 },
    };
}

const Button = enum { defaults, save, load, advanced, previous, launch, load_game };
fn buttonRect(b: Button) ui.Rect {
    return switch (b) {
        .defaults => .{ .x = 393, .y = 412, .w = 172, .h = 22 },
        .save => .{ .x = 393, .y = 438, .w = 172, .h = 22 },
        .load => .{ .x = 393, .y = 464, .w = 172, .h = 22 },
        .advanced => .{ .x = 393, .y = 526, .w = 172, .h = 22 },
        .previous => .{ .x = 11, .y = 575, .w = 172, .h = 22 },
        .launch => .{ .x = 314, .y = 576, .w = 172, .h = 22 },
        .load_game => .{ .x = 616, .y = 575, .w = 172, .h = 22 },
    };
}

/// The map select window: 407 x 288 at (196, 156); 14 rows of 345 x 14
/// at (31, 30 + 16k), OK and Cancel at y 260.
const ms: ui.Rect = .{ .x = 196, .y = 156, .w = 407, .h = 288 };
const ms_rows = 14;
const ms_row_x = 31;
const ms_row_y = 30;
const ms_row_w = 345;
const ms_row_h = 14;
const ms_ok: ui.Rect = .{ .x = ms.x + 17, .y = ms.y + 260, .w = 104, .h = 22 };
const ms_cancel: ui.Rect = .{ .x = ms.x + 272, .y = ms.y + 260, .w = 104, .h = 22 };
const ms_up: ui.Rect = .{ .x = ms.x + 385, .y = ms.y + 31, .w = 19, .h = 15 };
const ms_bar: ui.Rect = .{ .x = ms.x + 385, .y = ms.y + 46, .w = 19, .h = 186 };
const ms_down: ui.Rect = .{ .x = ms.x + 385, .y = ms.y + 232, .w = 19, .h = 15 };

/// The Advanced window: 500 x 450 at (150, 75).
const adv: ui.Rect = .{ .x = 150, .y = 75, .w = 500, .h = 450 };
const adv_close: ui.Rect = .{ .x = adv.x + 20, .y = adv.y + 420, .w = 104, .h = 22 };
const adv_default: ui.Rect = .{ .x = adv.x + 376, .y = adv.y + 420, .w = 104, .h = 22 };

const AdvToggle = enum { warp, resources, officers, tech, infinite, physics, trade, give, ferengi, random_map, peace, auto_special, mothers };
/// Left column (box on the right) at x 42, right column (box on the
/// left) at x 285; rows 26 apart from y 79. The first two left rows
/// (observers, lock game) are network only.
fn advToggleRect(t: AdvToggle) ui.Rect {
    const col: f32, const row: f32 = switch (t) {
        .warp => .{ 42, 2 },
        .resources => .{ 42, 3 },
        .officers => .{ 42, 4 },
        .tech => .{ 42, 5 },
        .infinite => .{ 42, 6 },
        .physics => .{ 42, 7 },
        .trade => .{ 285, 0 },
        .give => .{ 285, 1 },
        .ferengi => .{ 285, 2 },
        .random_map => .{ 285, 3 },
        .peace => .{ 285, 4 },
        .auto_special => .{ 285, 5 },
        .mothers => .{ 285, 6 },
    };
    return .{ .x = adv.x + col, .y = adv.y + 79 + row * 26, .w = 163, .h = 24 };
}

const AdvSlider = enum { damage, build_time, game_speed, depth, ai_build, ai_cost, unit_cost };
const slider_w = 183;
const slider_h = 14;
const slider_end = 16;
/// Each slider: its place, range, title label (section, key, x, y) and
/// the end labels (left, right).
const SliderDef = struct { x: f32, y: f32, min: u8, max: u8, section: []const u8, key: []const u8, lx: f32, ly: f32, left: []const u8, right: []const u8 };
fn sliderDef(s: AdvSlider) SliderDef {
    return switch (s) {
        .damage => .{ .x = 34, .y = 53, .min = 1, .max = 39, .section = "game_settings", .key = "damage", .lx = 24, .ly = 36, .left = "light", .right = "heavy" },
        .build_time => .{ .x = 277, .y = 53, .min = 1, .max = 59, .section = "game_settings", .key = "global_build_time", .lx = 267, .ly = 36, .left = "fast", .right = "slow" },
        .game_speed => .{ .x = 34, .y = 303, .min = 1, .max = 6, .section = "game_settings", .key = "game_speed", .lx = 24, .ly = 287, .left = "slow", .right = "fast" },
        .depth => .{ .x = 34, .y = 335, .min = 0, .max = 2, .section = "game_settings", .key = "depth", .lx = 24, .ly = 319, .left = "shallow", .right = "deep" },
        .ai_build => .{ .x = 277, .y = 278, .min = 0, .max = 20, .section = "multiplayer_setup", .key = "build_time", .lx = 277, .ly = 261, .left = "hard", .right = "easy" },
        .ai_cost => .{ .x = 277, .y = 311, .min = 0, .max = 20, .section = "multiplayer_setup", .key = "resource_cost", .lx = 277, .ly = 294, .left = "hard", .right = "easy" },
        .unit_cost => .{ .x = 277, .y = 344, .min = 1, .max = 40, .section = "game_settings", .key = "global_unit_cost", .lx = 267, .ly = 327, .left = "low", .right = "high" },
    };
}

const Column = enum { name, race, team };

const Hit = union(enum) {
    combo: struct { col: Column, row: u8 },
    comm: u8,
    colour: u8,
    random,
    toggle: Toggle,
    button: Button,
    item: u8,
    map_row: u8,
    map_ok,
    map_cancel,
    map_up,
    map_down,
    adv_toggle: AdvToggle,
    adv_slider: AdvSlider,
    adv_close,
    adv_default,
    spot: u8,
};

pub const GameSetup = struct {
    gpa: Allocator,
    io: Io,
    install_dir: Io.Dir,
    user: *const armada.userdata.UserData,
    arena: std.heap.ArenaAllocator,
    index: armada.textures.TextureIndex,
    hud: render.hud.Hud,
    labels: armada.labelmap.LabelMap = .{},
    strings: armada.script.strings.Table = .{},
    bitmaps: [bitmap_paths.len]?ui.Texture = @splat(null),
    audio: ?*render.audio.Audio = null,
    button_gain: f32 = 1,
    /// The multiplayer maps (bzn/mp*.bzn) and the one chosen.
    maps: []const []const u8,
    map: usize = 0,
    preview: ?ui.Texture = null,
    preview_map: ?usize = null,
    /// The map's start spots on the MiniMap (top-left of each 10 x 10).
    spots: [slots][2]f32 = undefined,
    spot_count: usize = 0,
    config: Config = .{},
    /// The row the colour buttons set (the Comm squares choose it).
    selected: u8 = 0,
    /// The list open: its column and row.
    open: ?struct { col: Column, row: u8 } = null,
    window: enum { none, map_select, advanced } = .none,
    /// Map select: first row shown and the map picked.
    ms_top: usize = 0,
    ms_pick: usize = 0,
    hover: ?Hit = null,
    pressed: ?Hit = null,
    dragging: ?AdvSlider = null,
    rng: std.Random.DefaultPrng,
    /// The local player's name (row 1).
    player_name: []const u8 = "Player",
    /// teamcolor.odf, for the colour buttons and Comm squares.
    team_colours: []const armada.teamcolors.Colour = &.{},
    /// RTS_CFG.h's computer player handicaps, shown under the players.
    handicap: armada.sim.skirmish.AiHandicap = .{},
    /// RTS_CFG.h's MP_OFFICER_LIMIT: the Officer Limit button's entries
    /// (label key and limit), in the file's order.
    officer_list: []const OfficerLimit = &.{},

    pub fn init(self: *GameSetup, gpa: Allocator, io: Io, install_dir: Io.Dir, user: *const armada.userdata.UserData, maps: []const []const u8) !void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .install_dir = install_dir,
            .user = user,
            .arena = .init(gpa),
            .index = try armada.textures.TextureIndex.open(gpa, io, install_dir),
            .hud = undefined,
            .maps = maps,
            .rng = .init(@truncate(@as(u96, @bitCast(std.Io.Clock.real.now(io).nanoseconds)))),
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
        if (install_dir.readFileAlloc(io, "Dynamic_Localized_Strings.h", a, .limited(16 * 1024 * 1024))) |src| {
            self.strings = try armada.script.strings.parse(a, src);
        } else |_| {}
        self.team_colours = loadColours(gpa, io, install_dir, a);
        if (install_dir.readFileAlloc(io, "RTS_CFG.h", a, .limited(4 * 1024 * 1024))) |src| {
            var config: armada.cfg.Config = .{};
            if (armada.cfg.parse(a, &config, "RTS_CFG.h", src, null)) |_| {
                self.handicap = armada.sim.skirmish.AiHandicap.fromConfig(&config);
            } else |_| {}
        } else |_| {}
        self.officer_list = loadOfficerList(io, install_dir, a);
        var bitmaps = armada.files.openDir(io, install_dir, "bitmaps") catch return;
        defer bitmaps.close(io);
        for (bitmap_paths, 0..) |path, i| self.bitmaps[i] = options_mod.loadKeyed(gpa, io, bitmaps, path);
        self.loadSettings();
    }

    const OfficerLimit = struct { key: []const u8, limit: f32 };

    fn loadOfficerList(io: Io, install_dir: Io.Dir, a: Allocator) []const OfficerLimit {
        const src = install_dir.readFileAlloc(io, "RTS_CFG.h", a, .limited(4 * 1024 * 1024)) catch return &.{};
        var config: armada.cfg.Config = .{};
        armada.cfg.parse(a, &config, "RTS_CFG.h", src, null) catch return &.{};
        var rows = config.rows("MP_OFFICER_LIMIT") orelse return &.{};
        var list: std.ArrayList(OfficerLimit) = .empty;
        while (rows.next()) |row| {
            if (row.len < 2) continue;
            const key = row[0].asString() orelse continue;
            const limit = row[1].asFloat() orelse continue;
            list.append(a, .{ .key = key, .limit = @floatCast(limit) }) catch break;
        }
        return list.items;
    }

    /// The chosen Officer Limit, or null without the list.
    pub fn officerLimit(self: *const GameSetup) ?f32 {
        if (self.officer_list.len == 0) return null;
        return self.officer_list[self.config.officers % self.officer_list.len].limit;
    }

    fn loadColours(gpa: Allocator, io: Io, install_dir: Io.Dir, a: Allocator) []const armada.teamcolors.Colour {
        var odf_dir = armada.files.openDir(io, install_dir, "odf") catch return &.{};
        defer odf_dir.close(io);
        var other = armada.files.openDir(io, odf_dir, "other") catch return &.{};
        defer other.close(io);
        const src = other.readFileAlloc(io, "teamcolor.odf", a, .limited(64 * 1024)) catch return &.{};
        var db = armada.odf.Database.init(gpa);
        defer db.deinit();
        db.add("teamcolor.odf", "other", src) catch return &.{};
        const list = armada.teamcolors.load(a, &db) catch return &.{};
        for (@constCast(list)) |*c| c.name = a.dupe(u8, c.name) catch "";
        return list;
    }

    pub fn deinit(self: *GameSetup) void {
        for (&self.bitmaps) |*b| if (b.*) |t| t.deinit();
        if (self.preview) |t| t.deinit();
        self.hud.deinit();
        self.index.deinit(self.io);
        self.arena.deinit();
    }

    fn bitmap(self: *const GameSetup, b: Bitmap) ?*const ui.Texture {
        if (self.bitmaps[@backingInt(b)]) |*t| return t;
        return null;
    }

    fn label(self: *const GameSetup, section: []const u8, key: []const u8) []const u8 {
        return self.labels.get(section, key);
    }

    /// Slot `i`'s player name as the setup shows it (in `buf` for ours).
    pub fn playerName(self: *const GameSetup, i: usize, buf: []u8) []const u8 {
        return switch (self.config.slots[i].kind) {
            .player => self.player_name,
            .empty => "",
            else => |k| self.kindLabel(k, buf),
        };
    }

    /// A computer slot's label: the game's, and for ours the same with
    /// "(OpenSA2)" after it.
    fn kindLabel(self: *const GameSetup, k: Kind, buf: []u8) []const u8 {
        const base = self.setupLabel(switch (k) {
            .empty, .player => "empty",
            .easy, .opensa2_easy => "computer_easy",
            .medium, .opensa2_medium => "computer_medium",
            .hard, .opensa2_hard => "computer_hard",
        });
        if (!k.opensa2()) return base;
        return std.fmt.bufPrint(buf, "{s} (OpenSA2)", .{base}) catch base;
    }

    fn setupLabel(self: *const GameSetup, key: []const u8) []const u8 {
        return self.labels.get("multiplayer_setup", key);
    }

    pub fn mapName(self: *const GameSetup) []const u8 {
        return self.maps[self.map];
    }

    /// Players the map takes: the NN of mpNN*.bzn.
    pub fn maxPlayers(name: []const u8) usize {
        if (name.len >= 4) if (std.fmt.parseInt(usize, name[2..4], 10)) |n| return std.math.clamp(n, 2, slots) else |_| {};
        return 2;
    }

    /// The map's title (Dynamic_Localized_Strings: <STEM>_MAP_NAME).
    fn mapTitle(self: *const GameSetup, buf: []u8, name: []const u8) []const u8 {
        const stem = name[0 .. std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len];
        if (stem.len + 9 > buf.len) return stem;
        const key = std.fmt.bufPrint(buf, "{s}_MAP_NAME", .{stem}) catch return stem;
        _ = std.ascii.upperString(key, key);
        const t = self.strings.get(key);
        return if (t.len > 0 and !std.mem.eql(u8, t, key)) t else stem;
    }

    // -------------------------------------------------------- setup rules

    /// Chooses map `i`: slots past its player count are emptied.
    pub fn chooseMap(self: *GameSetup, i: usize) void {
        if (self.maps.len == 0) return;
        const to = @min(i, self.maps.len - 1);
        if (to != self.map) self.config.start = 0;
        self.map = to;
        const n = maxPlayers(self.maps[self.map]);
        for (self.config.slots[n..]) |*s| if (s.kind != .player) {
            s.kind = .empty;
            s.colour = 0;
        };
        if (self.selected >= n) self.selected = 0;
    }

    fn colourTaken(self: *const GameSetup, c: u8, except: usize) bool {
        for (self.config.slots, 0..) |s, i| if (i != except and s.kind != .empty and s.colour == c) return true;
        return false;
    }

    fn freeColour(self: *const GameSetup, row: usize) u8 {
        var c: u8 = 1;
        while (c <= slots) : (c += 1) if (!self.colourTaken(c, row)) return c;
        return 1;
    }

    fn rowCount(self: *const GameSetup) usize {
        return if (self.maps.len == 0) slots else maxPlayers(self.maps[self.map]);
    }

    /// Players taking part (not empty), for Launch.
    pub fn playerCount(self: *const GameSetup) usize {
        var n: usize = 0;
        for (self.config.slots) |s| if (s.kind != .empty) {
            n += 1;
        };
        return n;
    }

    /// The race played in `row`: Random picks one now.
    pub fn raceOf(self: *GameSetup, row: usize) []const u8 {
        const r = self.config.slots[row].race;
        if (r < races.len) return races[r];
        return races[self.rng.random().uintLessThan(usize, races.len)];
    }

    // -------------------------------------------------------- input

    fn hitAt(self: *const GameSetup, x: f32, y: f32) ?Hit {
        if (self.open) |o| {
            const box = comboRect(o.col, o.row);
            for (0..self.itemCount(o.col, o.row)) |k| {
                const r: ui.Rect = .{ .x = box.x, .y = box.y + item_h + @as(f32, @floatFromInt(k)) * item_h, .w = box.w, .h = item_h };
                if (r.contains(x, y)) return .{ .item = @intCast(k) };
            }
            return null;
        }
        switch (self.window) {
            .map_select => {
                if (ms_ok.contains(x, y)) return .map_ok;
                if (ms_cancel.contains(x, y)) return .map_cancel;
                if (ms_up.contains(x, y)) return .map_up;
                if (ms_down.contains(x, y)) return .map_down;
                for (0..ms_rows) |k| {
                    if (self.ms_top + k >= self.maps.len) break;
                    if (msRow(k).contains(x, y)) return .{ .map_row = @intCast(k) };
                }
                return null;
            },
            .advanced => {
                if (adv_close.contains(x, y)) return .adv_close;
                if (adv_default.contains(x, y)) return .adv_default;
                for (std.enums.values(AdvToggle)) |t| {
                    if (advToggleRect(t).contains(x, y)) return .{ .adv_toggle = t };
                }
                for (std.enums.values(AdvSlider)) |s| {
                    if (sliderRect(s).contains(x, y)) return .{ .adv_slider = s };
                }
                return null;
            },
            .none => {},
        }
        for (0..self.rowCount()) |k| {
            const row: u8 = @intCast(k);
            inline for (.{ Column.name, Column.race, Column.team }) |col| {
                if (comboRect(col, row).contains(x, y) and !(col == .name and row == 0)) return .{ .combo = .{ .col = col, .row = row } };
            }
            if (self.config.slots[k].kind != .empty and commRect(row).contains(x, y)) return .{ .comm = row };
        }
        for (0..slots) |k| if (colourRect(@intCast(k)).contains(x, y)) {
            const c: u8 = @intCast(k + 1);
            if (!self.colourTaken(c, self.selected)) return .{ .colour = c };
        };
        if (random_rect.contains(x, y)) return .random;
        if (!self.config.random_placement) for (self.spots[0..self.spot_count], 1..) |sp, n| {
            if (spotRect(sp).contains(x, y)) return .{ .spot = @intCast(n) };
        };
        for (std.enums.values(Toggle)) |t| {
            if (t == .spot_display and self.config.random_placement) continue;
            if (toggleRect(t).contains(x, y)) return .{ .toggle = t };
        }
        for (std.enums.values(Button)) |b| {
            if (buttonRect(b).contains(x, y)) return .{ .button = b };
        }
        return null;
    }

    fn same(a: ?Hit, b: ?Hit) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return std.meta.eql(x, y);
    }

    fn play(self: *GameSetup, name: []const u8) void {
        if (self.audio) |au| au.playTagged(name, self.button_gain, 0, -1);
    }

    pub fn mouseMove(self: *GameSetup, x: f32, y: f32) void {
        if (self.dragging) |s| {
            self.setSlider(s, x, true);
            return;
        }
        const was = self.hover;
        self.hover = self.hitAt(x, y);
        if (self.hover != null and !same(was, self.hover)) switch (self.hover.?) {
            .button, .random, .map_ok, .map_cancel, .adv_close, .adv_default => self.play("cornron.wav"),
            else => {},
        };
    }

    pub fn mouseDown(self: *GameSetup, x: f32, y: f32) void {
        const h = self.hitAt(x, y);
        if (h == null) {
            // A click beside an open list closes it.
            self.open = null;
            return;
        }
        if (h.? == .adv_slider) {
            const s = h.?.adv_slider;
            self.setSlider(s, x, false);
            const d = sliderDef(s);
            if (x >= adv.x + d.x + slider_end and x < adv.x + d.x + slider_w - slider_end) self.dragging = s;
            return;
        }
        self.pressed = h;
        self.play("cornrclk.wav");
    }

    pub fn mouseUp(self: *GameSetup, x: f32, y: f32) Result {
        self.dragging = null;
        const p = self.pressed orelse return .none;
        self.pressed = null;
        if (!same(self.hitAt(x, y), p)) return .none;
        return self.activate(p);
    }

    pub fn scrollBy(self: *GameSetup, d: i32) void {
        if (self.window != .map_select) return;
        const max = self.maps.len -| ms_rows;
        const t: i64 = @as(i64, @intCast(self.ms_top)) + d;
        self.ms_top = @intCast(std.math.clamp(t, 0, @as(i64, @intCast(max))));
    }

    /// Escape: closes a list or window, else Previous Menu.
    pub fn wheel(self: *GameSetup, _: f32, dy: f32) void {
        self.scrollBy(screen.rows(dy));
    }

    /// Escape: back.
    pub fn keyDown(self: *GameSetup, k: screen.Key) Result {
        return if (k.code == .escape and !k.repeat) self.back() else .none;
    }

    pub fn back(self: *GameSetup) Result {
        if (self.open != null) {
            self.open = null;
            return .none;
        }
        if (self.window != .none) {
            self.window = .none;
            return .none;
        }
        return .back;
    }

    fn activate(self: *GameSetup, h: Hit) Result {
        const c = &self.config;
        switch (h) {
            .combo => |o| self.open = .{ .col = o.col, .row = o.row },
            .item => |k| {
                const o = self.open orelse return .none;
                self.open = null;
                self.pick(o.col, o.row, k);
            },
            .comm => |r| self.selected = r,
            .colour => |col| c.slots[self.selected].colour = col,
            // The game's Random button does nothing when clicked (seen in
            // the game): it is drawn and clicks, nothing more.
            .random => {},
            .toggle => |t| switch (t) {
                .select_map => {
                    self.window = .map_select;
                    self.ms_pick = self.map;
                    self.ms_top = @min(self.map -| (ms_rows / 2), self.maps.len -| ms_rows);
                },
                .minimap => c.show_minimap = !c.show_minimap,
                .shroud => c.shroud = (c.shroud + 1) % 4,
                .placement => c.random_placement = !c.random_placement,
                .resources => c.resources = (c.resources + 1) % 3,
                .spot_display => c.spot_display = (c.spot_display + 1) % 3,
            },
            .button => |b| switch (b) {
                .defaults => self.resetDefaults(),
                .save => self.saveSettings(),
                .load => self.loadSettings(),
                .advanced => self.window = .advanced,
                .previous => return .back,
                .launch => return .launch,
                .load_game => return .load_game,
            },
            .map_row => |k| self.ms_pick = self.ms_top + k,
            .map_ok => {
                self.chooseMap(self.ms_pick);
                self.window = .none;
            },
            .map_cancel => self.window = .none,
            .map_up => self.scrollBy(-1),
            .map_down => self.scrollBy(1),
            .adv_toggle => |t| switch (t) {
                .warp => c.warp = !c.warp,
                .resources => c.resources = (c.resources + 1) % 3,
                .officers => c.officers = if (self.officer_list.len > 0) @intCast((c.officers + 1) % self.officer_list.len) else 0,
                .tech => c.tech = (c.tech + 1) % 6,
                .infinite => c.infinite_resources = !c.infinite_resources,
                .physics => c.trek_physics = !c.trek_physics,
                .trade => c.instant_trade = !c.instant_trade,
                .give => c.give_units = !c.give_units,
                .ferengi => c.ferengi = !c.ferengi,
                .random_map => c.random_map = !c.random_map,
                .peace => c.peace = (c.peace + 1) % 3,
                .auto_special => c.auto_special = !c.auto_special,
                .mothers => c.mothers_move = !c.mothers_move,
            },
            .adv_slider => {},
            .spot => |n| c.start = n,
            .adv_close => self.window = .none,
            .adv_default => self.resetAdvanced(),
        }
        return .none;
    }

    fn resetDefaults(self: *GameSetup) void {
        self.config = .{};
        self.selected = 0;
        self.chooseMap(self.map);
    }

    fn resetAdvanced(self: *GameSetup) void {
        const keep = self.config;
        self.config = .{};
        self.config.slots = keep.slots;
        self.config.show_minimap = keep.show_minimap;
        self.config.start = keep.start;
        self.config.shroud = keep.shroud;
        self.config.random_placement = keep.random_placement;
    }

    fn itemCount(self: *const GameSetup, col: Column, row: u8) usize {
        _ = self;
        _ = row;
        return switch (col) {
            .name => kinds.len,
            .race => races.len + 1,
            .team => observer + 1,
        };
    }

    fn itemText(self: *const GameSetup, col: Column, k: usize, buf: []u8) []const u8 {
        return switch (col) {
            .name => self.kindLabel(kinds[@min(k, kinds.len - 1)], buf),
            .race => self.raceName(k),
            .team => if (k == observer) self.setupLabel("observer") else blk: {
                const key = std.fmt.bufPrint(buf, "team_{d}", .{k + 1}) catch break :blk "";
                break :blk self.setupLabel(key);
            },
        };
    }

    fn raceName(self: *const GameSetup, k: usize) []const u8 {
        if (k >= races.len) return self.setupLabel("random");
        // The race ODF's displayKey (GUI_RD_*), a localised string.
        const keys = [_][]const u8{ "GUI_RD_FEDERATION", "GUI_RD_BORG", "GUI_RD_ROMULAN", "GUI_RD_KLINGON", "GUI_RD_CARDASSIAN", "GUI_RD_8472" };
        const t = self.strings.get(keys[k]);
        return if (t.len > 0) t else races[k];
    }

    fn pick(self: *GameSetup, col: Column, row: u8, k: u8) void {
        const s = &self.config.slots[row];
        switch (col) {
            .name => {
                const was_empty = s.kind == .empty;
                s.kind = kinds[k];
                if (s.kind == .empty) {
                    s.colour = 0;
                    if (self.selected == row) self.selected = 0;
                } else if (was_empty or self.colourTaken(s.colour, row)) s.colour = self.freeColour(row);
            },
            .race => s.race = k,
            .team => s.team = k,
        }
    }

    fn setSlider(self: *GameSetup, s: AdvSlider, x: f32, drag: bool) void {
        const d = sliderDef(s);
        const v = self.sliderPtr(s);
        const left = adv.x + d.x + slider_end;
        const right = adv.x + d.x + slider_w - slider_end;
        if (!drag and x < left) {
            v.* = @max(v.* -| 1, d.min);
        } else if (!drag and x >= right) {
            v.* = @min(v.* + 1, d.max);
        } else {
            const frac = std.math.clamp((x - left) / (right - left + 1), 0, 1);
            v.* = d.min + @as(u8, @intFromFloat(frac * @as(f32, @floatFromInt(d.max - d.min))));
        }
    }

    fn sliderPtr(self: *GameSetup, s: AdvSlider) *u8 {
        const c = &self.config;
        return switch (s) {
            .damage => &c.damage,
            .build_time => &c.build_time,
            .game_speed => &c.game_speed,
            .depth => &c.depth,
            .ai_build => &c.ai_build,
            .ai_cost => &c.ai_cost,
            .unit_cost => &c.unit_cost,
        };
    }

    // -------------------------------------------------------- settings file

    /// The setup and its map as JSON (armada.jsonsave): fields a newer
    /// setup adds keep their defaults. The binary gamesetup.cfg of earlier
    /// development builds is not read.
    const settings_file = "gamesetup.json";

    const Saved = struct {
        config: Config = .{},
        map: []const u8 = "",
    };

    const Ctx = struct {
        arena: Allocator,
        gpa: Allocator,
        pub fn jsonPtr(_: Ctx, comptime T: type, _: *const T) armada.jsonsave.Error!armada.jsonsave.PtrId {
            @compileError("no pointers in the setup");
        }
        pub fn jsonFromPtr(_: Ctx, comptime T: type, _: armada.jsonsave.PtrId) armada.jsonsave.Error!*const T {
            @compileError("no pointers in the setup");
        }
    };

    /// Save Settings: the setup and the map, in opensa2's folder.
    fn saveSettings(self: *GameSetup) void {
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        const ctx: Ctx = .{ .arena = undefined, .gpa = undefined };
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
        armada.jsonsave.write(&jw, ctx, Saved{ .config = self.config, .map = self.mapName() }) catch return;
        self.user.write(self.io, settings_file, out.written()) catch |err|
            std.debug.print("opensa2: cannot save {s} ({t})\n", .{ settings_file, err });
    }

    /// Load Settings (and on opening): what Save Settings saved.
    fn loadSettings(self: *GameSetup) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const bytes = self.user.read(self.io, a, settings_file, 64 * 1024) orelse return self.chooseMap(self.map);
        const ctx: Ctx = .{ .arena = a, .gpa = a };
        var saved: Saved = .{};
        const tree = armada.jsonsave.parse(a, bytes) catch return;
        armada.jsonsave.readInto(tree, ctx, &saved) catch return;
        const c = &saved.config;
        for (c.slots) |sl| if (sl.race > random_race or sl.team > observer or sl.colour > slots) return;
        c.slots[0].kind = .player;
        self.config = c.*;
        for (self.maps, 0..) |m, i| if (std.ascii.eqlIgnoreCase(m, saved.map)) {
            self.map = i;
        };
        self.chooseMap(self.map);
    }

    // -------------------------------------------------------- drawing

    fn comboRect(col: Column, row: u8) ui.Rect {
        const y = row_y0 + @as(f32, @floatFromInt(row)) * row_step;
        return switch (col) {
            .name => .{ .x = name_x, .y = y, .w = name_w, .h = combo_h },
            .race => .{ .x = race_x, .y = y, .w = race_w, .h = combo_h },
            .team => .{ .x = team_x, .y = y, .w = team_w, .h = combo_h },
        };
    }

    fn commRect(row: u8) ui.Rect {
        return .{ .x = comm_x, .y = row_y0 + @as(f32, @floatFromInt(row)) * row_step, .w = 16, .h = 16 };
    }

    fn colourRect(k: u8) ui.Rect {
        return .{ .x = colour_x0 + @as(f32, @floatFromInt(k)) * 20, .y = colour_y, .w = 16, .h = 16 };
    }

    fn msRow(k: usize) ui.Rect {
        return .{ .x = ms.x + ms_row_x, .y = ms.y + ms_row_y + @as(f32, @floatFromInt(k)) * 16, .w = ms_row_w, .h = ms_row_h };
    }

    fn sliderRect(s: AdvSlider) ui.Rect {
        const d = sliderDef(s);
        return .{ .x = adv.x + d.x, .y = adv.y + d.y, .w = slider_w, .h = slider_h };
    }

    fn blit(self: *const GameSetup, u: *const ui.Ui, b: Bitmap, r: ui.Rect) void {
        if (self.bitmap(b)) |t| u.draw(t, r, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
    }

    /// Normal, over or down bitmap of a button at `base`.
    fn stateOf(self: *const GameSetup, h: Hit, base: Bitmap) Bitmap {
        const over = same(self.hover, h);
        const down = over and same(self.pressed, h);
        return @fromBackingInt(@intCast(@backingInt(base) + @as(u8, if (down) 2 else if (over) 1 else 0)));
    }

    fn fill(u: *const ui.Ui, white_tex: *const ui.Texture, r: ui.Rect, c: [4]f32) void {
        u.draw(white_tex, r, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, c);
    }

    fn colourRgb(self: *const GameSetup, c: u8) [4]f32 {
        const rgb = armada.teamcolors.byIndex(self.team_colours, c) orelse return .{ 0.5, 0.5, 0.5, 1 };
        return .{ rgb[0], rgb[1], rgb[2], 1 };
    }

    pub fn draw(self: *GameSetup, u: *const ui.Ui, _: screen.Frame) void {
        const white_tex = &self.hud.white;
        if (self.bitmap(.background)) |t| u.drawAt(t, 0, 0);
        self.hud.text(u, title_size, title_rect.x, title_rect.y, white, self.setupLabel("title"));
        // Column headers (TextLabels at y 54).
        const headers = [_]struct { []const u8, f32 }{ .{ "comm", 16 }, .{ "player_name", 60 }, .{ "side", 213 }, .{ "teams", 377 } };
        for (headers) |hd| self.hud.text(u, header_size, hd[1], 54 - 2, light, self.setupLabel(hd[0]));

        var buf: [128]u8 = undefined;
        var nb: [32]u8 = undefined;
        const n = self.rowCount();
        for (0..n) |k| {
            const row: u8 = @intCast(k);
            const s = self.config.slots[k];
            if (s.kind != .empty) {
                fill(u, white_tex, commRect(row), self.colourRgb(s.colour));
                if (self.selected == row) {
                    // The chosen player's square is framed.
                    const r = commRect(row);
                    fill(u, white_tex, .{ .x = r.x - 1, .y = r.y - 1, .w = r.w + 2, .h = 1 }, white);
                    fill(u, white_tex, .{ .x = r.x - 1, .y = r.y + r.h, .w = r.w + 2, .h = 1 }, white);
                    fill(u, white_tex, .{ .x = r.x - 1, .y = r.y, .w = 1, .h = r.h }, white);
                    fill(u, white_tex, .{ .x = r.x + r.w, .y = r.y, .w = 1, .h = r.h }, white);
                }
            }
            var lb: [96]u8 = undefined;
            const name_text = switch (s.kind) {
                .player => self.player_name,
                else => |kd| self.kindLabel(kd, &lb),
            };
            self.drawCombo(u, .name, row, name_text, if (s.kind == .player) own_name else button_text);
            self.drawCombo(u, .race, row, self.raceName(s.race), button_text);
            self.drawCombo(u, .team, row, self.itemText(.team, s.team, &nb), button_text);
        }

        // Random and the colours; colours in use show black.
        const rb = self.stateOf(.random, .center);
        self.blit(u, rb, random_rect);
        self.hud.textCentered(u, text_size, random_rect, white, self.setupLabel("random"));
        for (0..slots) |k| {
            const c: u8 = @intCast(k + 1);
            const taken = self.colourTaken(c, self.selected);
            fill(u, white_tex, colourRect(@intCast(k)), if (taken) .{ 0.08, 0.08, 0.08, 1 } else self.colourRgb(c));
        }

        self.drawHandicaps(u);

        // The map.
        if (self.maps.len > 0) {
            const name = self.mapName();
            self.hud.text(u, header_size, map_name_at[0], map_name_at[1], light, self.mapTitle(&buf, name));
            const players = std.fmt.bufPrint(&nb, "{d} {s}", .{ maxPlayers(name), self.setupLabel("players") }) catch "";
            self.hud.text(u, header_size, map_players_at[0], map_players_at[1], light, players);
            self.hud.text(u, header_size, map_type_at[0], map_type_at[1], light, self.strings.get("GT_TEAM_OBJECTIVES"));
            self.drawPreview(u);
        }

        // Toggles: the box at the left, the text beside it.
        const shroud_keys = [_][]const u8{ "shroud_fog_on_on", "shroud_fog_off_on", "shroud_fog_on_off", "shroud_fog_off_off" };
        const sr_keys = [_][]const u8{ "sr_normal", "sr_lots", "sr_unlimited" };
        const c = self.config;
        self.drawToggle(u, .select_map, .mapbutt, false, self.setupLabel("select_map"));
        // The game reads "hide_minimap_off" for both states.
        self.drawToggle(u, .minimap, .mapbutt, c.show_minimap, self.setupLabel("hide_minimap_off"));
        self.drawToggle(u, .shroud, .mapbutt, false, self.setupLabel(shroud_keys[c.shroud % 4]));
        self.drawToggle(u, .placement, .mapbutt, c.random_placement, self.setupLabel(if (c.random_placement) "fixed_placement_on" else "fixed_placement_off"));
        // Fixed placement adds the start location display button.
        if (!c.random_placement) self.drawToggle(u, .spot_display, .mapbutt, false, self.setupLabel(spot_display_keys[c.spot_display % 3]));
        self.drawToggle(u, .resources, .opt, false, self.setupLabel(sr_keys[c.resources % 3]));

        const button_keys = [_]struct { Button, Bitmap, []const u8, []const u8 }{
            .{ .defaults, .center, "multiplayer_setup", "defaultSettings" },
            .{ .save, .center, "multiplayer_setup", "save" },
            .{ .load, .center, "multiplayer_setup", "load" },
            .{ .advanced, .center, "multiplayer_setup", "advanced" },
            .{ .previous, .left, "multiplayer_setup", "previous_menu" },
            .{ .launch, .center, "multiplayer_setup", "launch" },
            .{ .load_game, .right, "escape_menu", "load_game" },
        };
        for (button_keys) |b| {
            const r = buttonRect(b[0]);
            self.blit(u, self.stateOf(.{ .button = b[0] }, b[1]), r);
            const footer = b[0] == .previous or b[0] == .launch or b[0] == .load_game;
            self.hud.textCentered(u, if (footer) footer_size else text_size, r, button_text, self.label(b[2], b[3]));
        }

        switch (self.window) {
            .none => {},
            .map_select => self.drawMapSelect(u),
            .advanced => self.drawAdvanced(u),
        }
        if (self.open) |o| self.drawList(u, o.col, o.row);
    }

    /// Ours: what each difficulty of computer player in the game pays and
    /// how long it builds, as the original gives them without saying so
    /// (RTS_CFG.h's *_AI_COST_HANDICAP and *_AI_SPEED_HANDICAP, times the
    /// AI Resource Cost and AI Build Time sliders).
    fn drawHandicaps(self: *GameSetup, u: *const ui.Ui) void {
        var used: [3]bool = @splat(false);
        for (self.config.slots[0..self.rowCount()]) |s| switch (s.kind) {
            .easy, .opensa2_easy => used[0] = true,
            .medium, .opensa2_medium => used[1] = true,
            .hard, .opensa2_hard => used[2] = true,
            .player, .empty => {},
        };
        if (!used[0] and !used[1] and !used[2]) return;
        const names = [3][]const u8{ "Easy", "Medium", "Hard" };
        const cost_slider = @as(f32, @floatFromInt(self.config.ai_cost)) * 0.1;
        const build_slider = @as(f32, @floatFromInt(self.config.ai_build)) * 0.1;
        var y: f32 = handicap_y;
        self.hud.text(u, text_size, handicap_x, y, light, "Built-in computer handicaps (as in the original):");
        y += handicap_step;
        var buf: [128]u8 = undefined;
        for (0..3) |i| {
            if (!used[i]) continue;
            const cost = @round(self.handicap.cost[i] * cost_slider * 100);
            const time = @round(self.handicap.speed[i] * build_slider * 100);
            const line = std.fmt.bufPrint(&buf, "{s}: pays {d}% of the cost, builds in {d}% of the time", .{ names[i], cost, time }) catch continue;
            self.hud.text(u, text_size, handicap_x, y, button_text, line);
            y += handicap_step;
        }
    }

    fn drawCombo(self: *GameSetup, u: *const ui.Ui, col: Column, row: u8, text: []const u8, color: [4]f32) void {
        const base: Bitmap = switch (col) {
            .name => .oppo,
            .race => .race,
            .team => .team,
        };
        const r = comboRect(col, row);
        const h: Hit = .{ .combo = .{ .col = col, .row = row } };
        const b = if (col == .name and row == 0) base else self.stateOf(h, base);
        self.blit(u, b, r);
        // The text is centred left of the arrow.
        self.hud.textCentered(u, self.fitSize(text, r.w - 14), .{ .x = r.x, .y = r.y, .w = r.w - 12, .h = r.h }, color, text);
    }

    /// The combo text size, smaller for a text that would not fit `w`
    /// (our "(OpenSA2)" labels).
    fn fitSize(self: *const GameSetup, text: []const u8, w: f32) f32 {
        const tw = self.hud.textWidth(combo_size, text);
        if (tw <= w or tw <= 0) return combo_size;
        return combo_size * w / tw;
    }

    fn drawList(self: *GameSetup, u: *const ui.Ui, col: Column, row: u8) void {
        const back_bm: Bitmap, const glow_bm: Bitmap = switch (col) {
            .name => .{ .oppo_back, .oppo_glow },
            .race => .{ .race_back, .race_glow },
            .team => .{ .team_back, .team_glow },
        };
        const box = comboRect(col, row);
        var buf: [96]u8 = undefined;
        for (0..self.itemCount(col, row)) |k| {
            const r: ui.Rect = .{ .x = box.x, .y = box.y + item_h + @as(f32, @floatFromInt(k)) * item_h, .w = box.w, .h = item_h };
            const over = same(self.hover, .{ .item = @intCast(k) });
            self.blit(u, if (over) glow_bm else back_bm, r);
            const t = self.itemText(col, k, &buf);
            self.hud.textCentered(u, self.fitSize(t, r.w - 4), r, button_text, t);
        }
    }

    fn drawToggle(self: *GameSetup, u: *const ui.Ui, t: Toggle, base: Bitmap, on: bool, text: []const u8) void {
        // A ShellToggleButton only changes its text (ToggleButton
        // 0x5a68c0); the bitmap is drawn at its own size.
        _ = on;
        const r = toggleRect(t);
        if (self.bitmap(self.stateOf(.{ .toggle = t }, base))) |tex| u.drawAt(tex, r.x, r.y);
        // The text stops short of the map picture: a long one (the
        // shroud's) is drawn smaller to fit.
        const room = @min(r.w - 27, (if (r.x < preview_at[0]) preview_at[0] - 4 else 800) - (r.x + 27));
        const tw = self.hud.textWidth(text_size, text);
        const size: f32 = if (tw > room) text_size * room / tw else text_size;
        self.hud.text(u, size, r.x + 27, r.y + (r.h - size) / 2, white, text);
    }

    fn drawPreview(self: *GameSetup, u: *const ui.Ui) void {
        if (self.bitmap(.mapback)) |t| u.drawAt(t, preview_at[0], preview_at[1]);
        if (self.preview_map != self.map) {
            if (self.preview) |t| t.deinit();
            self.preview = self.loadPreview(self.mapName());
            self.loadSpots(self.mapName());
            self.preview_map = self.map;
        }
        if (self.config.show_minimap) if (self.preview) |*t| u.drawAt(t, preview_at[0], preview_at[1]);
        // Fixed placement: the start spots, TeamColor "empty" (grey); the
        // one picked white.
        if (!self.config.random_placement) for (self.spots[0..self.spot_count], 1..) |sp, n| {
            const picked = self.config.start == n;
            const grey = armada.teamcolors.byIndex(self.team_colours, 0) orelse [3]f32{ 0.5, 0.5, 0.5 };
            fill(u, &self.hud.white, spotRect(sp), if (picked) white else .{ grey[0], grey[1], grey[2], 1 });
        };
    }

    fn spotRect(sp: [2]f32) ui.Rect {
        return .{ .x = preview_at[0] + sp[0], .y = preview_at[1] + sp[1], .w = 10, .h = 10 };
    }

    /// The map's start locations (Camera_1..n) on the 150 x 150 MiniMap
    /// (AddStartSpots 0x5c7ec0): the map's longer side fills 150, the
    /// other is centred; z runs up the picture.
    fn loadSpots(self: *GameSetup, name: []const u8) void {
        self.spot_count = 0;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var dir = armada.files.openDir(self.io, self.install_dir, "bzn") catch return;
        defer dir.close(self.io);
        // The map list holds stems ("mp08walr"): the file is <stem>.bzn.
        const stem = name[0 .. std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len];
        const file = std.fmt.allocPrint(a, "{s}.bzn", .{stem}) catch return;
        const bytes = dir.readFileAlloc(self.io, file, a, .limited(256 * 1024 * 1024)) catch return;
        const map = armada.bzn.parse(a, bytes) catch return;
        const b = armada.bzn.mapBounds(map.header) orelse return;
        const sx = b[1][0] - b[0][0];
        const sz = b[1][2] - b[0][2];
        if (sx <= 0 or sz <= 0) return;
        var w: f32 = 150;
        var h: f32 = 150;
        var ox: f32 = 0;
        var oy: f32 = 0;
        const aspect = sx / sz;
        if (aspect > 1) {
            h = 150 / aspect;
            oy = (150 - h) * 0.5;
        } else if (aspect < 1) {
            w = aspect * 150;
            ox = (150 - w) * 0.5;
        }
        for (1..maxPlayers(name) + 1) |n| {
            const p = armada.sim.skirmish.startPoint(&map, n) orelse break;
            const fx = std.math.clamp((p[0] - b[0][0]) / sx, 0, 1);
            const fz = std.math.clamp((p[2] - b[0][2]) / sz, 0, 1);
            self.spots[self.spot_count] = .{ @trunc(fx * w + ox), @trunc(h - fz * h + oy) };
            self.spot_count += 1;
        }
    }

    /// Start spots (Camera_N, 1-based) for the players in slot order:
    /// random placement shuffles them; fixed gives the player the one
    /// picked and the others the rest in order.
    pub fn starts(self: *GameSetup, out: []u8) void {
        const n = @max(self.spot_count, maxPlayers(self.mapName()));
        var free: [slots]u8 = undefined;
        for (free[0..n], 1..) |*f, i| f.* = @intCast(i);
        var count = n;
        if (self.config.random_placement) self.rng.random().shuffle(u8, free[0..n]);
        for (out, 0..) |*o, i| {
            if (i == 0 and !self.config.random_placement and self.config.start > 0 and self.config.start <= n) {
                o.* = self.config.start;
                for (free[0..count], 0..) |f, k| if (f == o.*) {
                    std.mem.copyForwards(u8, free[k .. count - 1], free[k + 1 .. count]);
                    count -= 1;
                    break;
                };
                continue;
            }
            if (count == 0) {
                o.* = 0;
                continue;
            }
            o.* = free[0];
            std.mem.copyForwards(u8, free[0 .. count - 1], free[1..count]);
            count -= 1;
        }
    }

    /// bzn/<map>.bmp, the map's picture.
    fn loadPreview(self: *GameSetup, name: []const u8) ?ui.Texture {
        var bzn = armada.files.openDir(self.io, self.install_dir, "bzn") catch return null;
        defer bzn.close(self.io);
        const stem = name[0 .. std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len];
        var nb: [80]u8 = undefined;
        const file = std.fmt.bufPrint(&nb, "{s}.bmp", .{stem}) catch return null;
        return options_mod.loadKeyed(self.gpa, self.io, bzn, file);
    }

    fn drawMapSelect(self: *GameSetup, u: *const ui.Ui) void {
        self.blit(u, .map_select_bg, ms);
        var buf: [160]u8 = undefined;
        var tb: [64]u8 = undefined;
        for (0..ms_rows) |k| {
            const i = self.ms_top + k;
            if (i >= self.maps.len) break;
            const name = self.maps[i];
            const stem = name[0 .. std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len];
            // FileSelectButton::UpdateText: "<title> (<n> Players) (<file>)".
            const text = std.fmt.bufPrint(&buf, "{s} ({d} {s}) ({s})", .{ self.mapTitle(&tb, name), maxPlayers(name), self.setupLabel("players"), stem }) catch name;
            const r = msRow(k);
            const picked = i == self.ms_pick;
            if (picked) fill(u, &self.hud.white, r, .{ 0.25, 0.3, 0.4, 1 });
            self.hud.text(u, combo_size, r.x + 2, r.y + 1, if (picked) light else white, text);
        }
        self.blit(u, if (same(self.hover, .map_up)) .scroll_up_over else .scroll_up, ms_up);
        self.blit(u, .scroll_bar, ms_bar);
        if (self.maps.len > ms_rows) {
            const max: f32 = @floatFromInt(self.maps.len - ms_rows);
            const y = ms_bar.y + (ms_bar.h - 15) * @as(f32, @floatFromInt(self.ms_top)) / max;
            self.blit(u, .scroll_tab, .{ .x = ms_bar.x, .y = y, .w = 19, .h = 15 });
        }
        self.blit(u, if (same(self.hover, .map_down)) .scroll_down_over else .scroll_down, ms_down);
        self.blit(u, self.stateOf(.map_ok, .small_left), ms_ok);
        self.hud.textCentered(u, text_size, ms_ok, button_text, self.label("multiplayer_map_select", "select_map_button"));
        self.blit(u, self.stateOf(.map_cancel, .small_right), ms_cancel);
        self.hud.textCentered(u, text_size, ms_cancel, button_text, self.label("multiplayer_map_select", "cancel_button"));
    }

    fn drawAdvanced(self: *GameSetup, u: *const ui.Ui) void {
        self.blit(u, .advanced_bg, adv);
        const c = self.config;
        const tech_keys = [_][]const u8{ "tech_level_zero", "tech_level_one", "tech_level_two", "tech_level_three", "tech_level_four", "tech_level_five" };
        const peace_keys = [_][]const u8{ "timed_peace_one", "timed_peace_two", "timed_peace_three" };
        const sr_keys = [_][]const u8{ "sr_normal", "sr_lots", "sr_unlimited" };
        for (std.enums.values(AdvToggle)) |t| {
            const key = switch (t) {
                .warp => if (c.warp) "warp_enabled" else "warp_disabled",
                .resources => sr_keys[c.resources % 3],
                .officers => if (self.officer_list.len > 0) self.officer_list[c.officers % self.officer_list.len].key else "",
                .tech => tech_keys[c.tech % 6],
                .infinite => if (c.infinite_resources) "infinite_resources_on" else "infinite_resources_off",
                .physics => if (c.trek_physics) "trek_physics_on" else "trek_physics_off",
                .trade => if (c.instant_trade) "trade_instant" else "trade_convoy",
                .give => if (c.give_units) "give_units_on" else "give_units_off",
                .ferengi => if (c.ferengi) "ferengi_on" else "ferengi_off",
                .random_map => if (c.random_map) "random_map_create_on" else "random_map_create_off",
                .peace => peace_keys[c.peace % 3],
                .auto_special => if (c.auto_special) "auto_special_weaps_yes" else "auto_special_weaps_no",
                .mothers => if (c.mothers_move) "mothers_can_move_on" else "mothers_can_move_off",
            };
            const r = advToggleRect(t);
            const right_col = r.x > adv.x + 200;
            self.blit(u, self.stateOf(.{ .adv_toggle = t }, if (right_col) .adv_right else .adv_left), r);
            const text = self.setupLabel(key);
            const ty = r.y + (r.h - text_size) / 2;
            if (right_col) {
                self.hud.text(u, text_size, r.x + 25, ty, white, text);
            } else {
                self.hud.text(u, text_size, r.x + r.w - 27 - self.hud.textWidth(text_size, text), ty, white, text);
            }
        }
        for (std.enums.values(AdvSlider)) |s| {
            const d = sliderDef(s);
            const x = adv.x + d.x;
            const y = adv.y + d.y;
            // Title centred over 200 from lx; the end labels at the
            // slider's ends.
            const t = self.label(d.section, d.key);
            const ly = adv.y + d.ly;
            self.hud.textCentered(u, text_size, .{ .x = adv.x + d.lx, .y = ly, .w = 200, .h = 16 }, white, t);
            const left_t = self.label("game_settings", d.left);
            const right_t = self.label("game_settings", d.right);
            self.hud.text(u, text_size, x, ly + 1, white, left_t);
            self.hud.text(u, text_size, x + slider_w - self.hud.textWidth(text_size, right_t), ly + 1, white, right_t);
            if (self.bitmap(.slider)) |tex| u.drawAt(tex, x, y);
            const v = self.sliderPtr(s).*;
            const frac = @as(f32, @floatFromInt(v - d.min)) / @as(f32, @floatFromInt(d.max - d.min));
            const len = frac * (slider_w - 2 * slider_end);
            if (len > 0) fill(u, &self.hud.white, .{ .x = x + slider_end, .y = y + slider_h / 2 - 2, .w = len, .h = 4 }, .{ 0, 0, 1, 1 });
        }
        self.blit(u, self.stateOf(.adv_close, .small_left), adv_close);
        self.hud.textCentered(u, text_size, adv_close, button_text, self.setupLabel("close"));
        self.blit(u, self.stateOf(.adv_default, .small_right), adv_default);
        self.hud.textCentered(u, text_size, adv_default, button_text, self.setupLabel("default"));
    }
};
