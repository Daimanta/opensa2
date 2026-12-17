//! The Admiral's Log (AdmiralsLogDlgProc 0x5e22c0): the statistics the
//! game shows after every game, won or lost, before moving on.
//!
//! Layout from odf/other/AdmiralsLog.odf (positions in the 800x600 shell):
//! - adLogBG behind everything; the current screen's frame
//!   (`background_<tab>`) at dialogWinRect (170, 60).
//! - Eight tabs (tabBmp_<n> / tabBmpH_<n> when chosen) from tabRect1,
//!   side by side (betweenTabSpace), with their names
//!   (ADLOG_<SCORE..TALLY>_TAB) in the button font (Impact 16,
//!   buttonTextColor).
//! - A button per player from playerButtonRect1, interPlayerHeight
//!   apart: the name, then the relation (Ally / Neutral / Enemy; nothing
//!   for the player) and "WINNER" for the winner, at (8, 5) in the button
//!   font; the race logo (<race>RaceIcon, 26x26 at (95, 11)) in the
//!   player's colour (DrawPlayerButton 0x5e9510).
//! - Save to text and Done (saveBmp / doneBmp at their rects).
//!
//! The Score, Military and Economy screens (ScreenInformation::
//! InitStaticScreen 0x5f64a0): column headers (label.map admiral_log) at
//! the screen's header rects in generalTextColor; below them a row per
//! player in the player's colour, 48 high, betweenPlayerSpace apart.
//! The cells are the CreateStaticLogText texts of each screen.

const std = @import("std");
const screen = @import("screen.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const armada = @import("armada");
const render = @import("render");
const ui = render.ui;
const play_mod = @import("play");
const sim = armada.sim;
const debrief = sim.debrief;
const single = @import("single.zig");

pub const tab_count = 8;
const tab_keys = [tab_count][]const u8{ "ADLOG_SCORE_TAB", "ADLOG_MILITARY_TAB", "ADLOG_ECONOMY_TAB", "ADLOG_TIMELINE_TAB", "ADLOG_BATTLES_TAB", "ADLOG_SHIPS_TAB", "ADLOG_BUILD_TAB", "ADLOG_TALLY_TAB" };

/// g_headerText: each screen's header labels (label.map admiral_log) and
/// the AdmiralsLog.odf rects they sit in.
const Column = struct { label: []const u8, rect: []const u8 };
const score_columns = [_]Column{
    .{ .label = "gamePts", .rect = "gamePtsHeaderRect" },
    .{ .label = "military", .rect = "militaryHeaderRect" },
    .{ .label = "economic", .rect = "economyHeaderRect" },
    .{ .label = "science", .rect = "scienceHeaderRect" },
    .{ .label = "total", .rect = "totalScoreHeaderRect" },
};
const military_columns = [_]Column{
    .{ .label = "ships", .rect = "shipsHeaderRect" },
    .{ .label = "stations", .rect = "stationsHeaderRect" },
    .{ .label = "planets", .rect = "planetsHeaderRect" },
    .{ .label = "total", .rect = "totalMilHeaderRect" },
};
const economy_columns = [_]Column{
    .{ .label = "dilithium", .rect = "dilithiumHeaderRect" },
    .{ .label = "latinum", .rect = "latinumHeaderRect" },
    .{ .label = "metal", .rect = "metalHeaderRect" },
    .{ .label = "crew", .rect = "crewHeaderRect" },
    .{ .label = "trade", .rect = "tradeHeaderRect" },
    .{ .label = "total", .rect = "totalEconHeaderRect" },
};

/// Pixel heights of the game font for the shell's Windows fonts (as the
/// other shell screens): the button font, the headers, and the cells
/// (screenshots of the original: Military's lines about 20 apart, the
/// Economy's smaller, bold face 12 apart).
const button_size = 13;
const header_size = 14;
const cell_size = 14;
const cell_line = 20;
const economy_size = 12;
const economy_line = 12;
/// Rows of a player (the data rects are 48 high).
const row_h = 48;

pub const Result = enum { none, done };

const Button = union(enum) { tab: u8, player: u8, save, done, filter: u8, sort: u8, scroll_up, scroll_down };

const filter_keys = [_][]const u8{ "ADLOG_FILTER_ALL", "ADLOG_FILTER_ASSAULT", "ADLOG_FILTER_BATTLESHIP", "ADLOG_FILTER_DESTROYER", "ADLOG_FILTER_SCIENCE", "ADLOG_FILTER_OTHER" };

/// ShipsScreenInformation::InFilterSet: which ship classes each filter
/// shows (assault and cruisers; battleships; destroyers and frigates;
/// special; the rest).
fn inFilter(filter: u8, class: u8) bool {
    return switch (filter) {
        1 => class == 0 or class == 2,
        2 => class == 1,
        3 => class == 3 or class == 4,
        4 => class == 11,
        5 => switch (class) {
            5, 6, 7, 8, 9, 10, 12 => true,
            else => false,
        },
        else => true,
    };
}

/// The Build screen's header labels (label.map admiral_log), rects and
/// sort buttons' x (classHeaderX ...).
const build_columns = [_]struct { label: []const u8, rect: []const u8, x: []const u8 }{
    .{ .label = "class", .rect = "classHeaderRect", .x = "classHeaderX" },
    .{ .label = "stardate", .rect = "stardateHeaderRect", .x = "stardateHeaderX" },
    .{ .label = "num_built", .rect = "builtHeaderRect", .x = "builtHeaderX" },
    .{ .label = "num_lost", .rect = "lostHeaderRect", .x = "lostHeaderX" },
};
const tally_columns = [_]Column{
    .{ .label = "class", .rect = "tallyClassHeaderRect" },
    .{ .label = "built", .rect = "tallyBuiltHeaderRect" },
    .{ .label = "lost", .rect = "tallyLostHeaderRect" },
    .{ .label = "kills_with", .rect = "tallyKillsHeaderRet" },
    .{ .label = "destroyed", .rect = "tallyDestroyedHeaderRect" },
};

/// A Build screen row: one unit type of the player.
const BuildRow = struct { unit: []const u8, first: u64, built: u32, lost: u32 };

/// The scoring weights (ADLOG_CFG.h) and the winner's bonus (RTS_CFG.h
/// cfgWINNERS_BONUS).
const Weights = struct {
    ships_killed: f32 = 2000,
    ships_lost: f32 = -100,
    ships_built: f32 = 200,
    stations_killed: f32 = 5000,
    stations_lost: f32 = -500,
    stations_built: f32 = 500,
    planets_colonized: f32 = 10000,
    planets_lost: f32 = -5000,
    dilithium_gathered: f32 = 1,
    dilithium_spent: f32 = 1,
    dilithium_bought: f32 = -1,
    dilithium_sold: f32 = 1,
    latinum_gathered: f32 = 1,
    latinum_spent: f32 = 1,
    metal_gathered: f32 = 1,
    metal_spent: f32 = 1,
    metal_bought: f32 = -1,
    metal_sold: f32 = 1,
    biomatter_gathered: f32 = 1,
    biomatter_spent: f32 = 1,
    trade_profit: f32 = 10,
    winners_bonus: f32 = 5000,

    fn load(self: *Weights, config: *const armada.cfg.Config) void {
        inline for (@typeInfo(Weights).@"struct".field_names) |name| {
            var buf: [64]u8 = undefined;
            const key = cfgKey(&buf, name);
            if (config.getFloat(key)) |v| @field(self, name) = @floatCast(v);
        }
    }

    /// "ships_killed" -> "cfgShipsKilled"; "winners_bonus" ->
    /// "cfgWINNERS_BONUS".
    fn cfgKey(buf: []u8, name: []const u8) []const u8 {
        if (std.mem.eql(u8, name, "winners_bonus")) return "cfgWINNERS_BONUS";
        var n: usize = 0;
        for ("cfg") |c| {
            buf[n] = c;
            n += 1;
        }
        var upper = true;
        for (name) |c| {
            if (c == '_') {
                upper = true;
                continue;
            }
            buf[n] = if (upper) std.ascii.toUpper(c) else c;
            upper = false;
            n += 1;
        }
        return buf[0..n];
    }
};

/// Every player's scores, as the three screens compute them
/// (m_score of Military and Economy, the Score screen's sum).
const Scores = struct {
    game: i32 = 0,
    military: i32 = 0,
    economy: i32 = 0,
    science: i32 = 0,

    fn total(self: Scores) i32 {
        return self.game + self.military + self.economy + self.science;
    }
};

pub const AdLog = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    index: armada.textures.TextureIndex,
    hud: render.hud.Hud,
    labels: armada.labelmap.LabelMap = .{},
    strings: armada.script.strings.Table = .{},
    /// AdmiralsLog.odf keys (lowercased) and their values.
    layout: std.StringHashMapUnmanaged([]const armada.odf.Token) = .empty,
    textures: std.StringHashMapUnmanaged(?ui.Texture) = .empty,
    bitmaps_dir: ?Io.Dir = null,
    weights: Weights = .{},
    report: play_mod.Report,
    scores: []Scores = &.{},
    tab: u8 = 0,
    player: u8 = 0,
    /// Rows scrolled off the top on the Ships (entries) and Build (rows)
    /// screens.
    scroll: [tab_count]usize = @splat(0),
    /// Ships screen filter (All, Assault, Battleship, Destroyer, Science,
    /// Other).
    filter: u8 = 0,
    /// Build screen order: column and direction.
    sort: struct { column: u8 = 1, descending: bool = false } = .{},
    /// cfgINITIAL_STARDATE and cfgSTARDATE_PER_SECOND (RTS_CFG.h).
    initial_stardate: f32 = 56123.1,
    stardate_rate: f32 = 0.01389,
    hover: ?Button = null,
    pressed: ?Button = null,
    button_text: [4]f32 = .{ 0.613, 0.629, 0.648, 1 },
    general_text: [4]f32 = .{ 0.41, 0.41, 0.41, 1 },
    audio: ?*render.audio.Audio = null,
    button_gain: f32 = 1,
    /// opensa2's folder (Save to text writes there).
    user: ?*const armada.userdata.UserData = null,
    /// The last Save to text result, shown at the bottom.
    save_message: []const u8 = "",

    /// Loads the layout and pictures; `report` is copied into the
    /// screen's arena. The caller keeps the result at a fixed address.
    pub fn init(self: *AdLog, gpa: Allocator, io: Io, install_dir: Io.Dir, report: play_mod.Report) !void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .index = try armada.textures.TextureIndex.open(gpa, io, install_dir),
            .hud = undefined,
            .report = report,
        };
        errdefer {
            self.index.deinit(io);
            self.arena.deinit();
        }
        self.hud = try render.hud.Hud.init(gpa, io, install_dir, &self.index, "federation");
        const a = self.arena.allocator();
        self.report.log = try report.log.clone(a);
        for (self.report.log.battles.items) |*b| b.place = try a.dupe(u8, b.place);
        for (self.report.log.records.items) |*r| {
            r.odf = try a.dupe(u8, r.odf);
            r.unit_name = try a.dupe(u8, r.unit_name);
            r.name = try a.dupe(u8, r.name);
        }
        self.report.players = try a.dupe(play_mod.ReportPlayer, report.players);
        for (@constCast(self.report.players)) |*p| {
            p.name = try a.dupe(u8, p.name);
            p.race = try a.dupe(u8, p.race);
        }
        if (install_dir.readFileAlloc(io, "label.map", a, .limited(4 * 1024 * 1024))) |src| {
            self.labels = try armada.labelmap.parse(a, src);
        } else |_| {}
        if (install_dir.readFileAlloc(io, "Dynamic_Localized_Strings.h", a, .limited(16 * 1024 * 1024))) |src| {
            self.strings = try armada.script.strings.parse(a, src);
        } else |_| {}
        for ([_][]const u8{ "ADLOG_CFG.h", "RTS_CFG.h" }) |name| {
            const src = install_dir.readFileAlloc(io, name, a, .limited(4 * 1024 * 1024)) catch continue;
            var config: armada.cfg.Config = .{};
            armada.cfg.parse(a, &config, name, src, null) catch {};
            self.weights.load(&config);
            if (config.getFloat("cfgINITIAL_STARDATE")) |v| self.initial_stardate = @floatCast(v);
            if (config.getFloat("cfgSTARDATE_PER_SECOND")) |v| self.stardate_rate = @floatCast(v);
        }
        try self.loadLayout(install_dir);
        if (self.color("buttonTextColor")) |c| self.button_text = c;
        if (self.color("generalTextColor")) |c| self.general_text = c;
        self.bitmaps_dir = armada.files.openDir(io, install_dir, "bitmaps") catch null;
        self.scores = try a.alloc(Scores, self.report.players.len);
        for (self.report.players, self.scores) |p, *s| s.* = self.computeScores(p);
    }

    pub fn deinit(self: *AdLog) void {
        var it = self.textures.valueIterator();
        while (it.next()) |t| if (t.*) |tx| tx.deinit();
        if (self.bitmaps_dir) |d| d.close(self.io);
        self.hud.deinit();
        self.index.deinit(self.io);
        self.arena.deinit();
    }

    fn loadLayout(self: *AdLog, install_dir: Io.Dir) !void {
        const a = self.arena.allocator();
        var odf_dir = armada.files.openDir(self.io, install_dir, "odf") catch return;
        defer odf_dir.close(self.io);
        var other = armada.files.openDir(self.io, odf_dir, "other") catch return;
        defer other.close(self.io);
        const src = readAnyCase(self.io, other, "AdmiralsLog.odf", a) catch |err| {
            std.debug.print("opensa2: no AdmiralsLog.odf ({t})\n", .{err});
            return;
        };
        const file = try armada.odf.parse(a, "AdmiralsLog.odf", src);
        for (file.items) |item| switch (item) {
            .entry => |e| try self.layout.put(a, e.key, e.tokens),
            .include => {},
        };
    }

    fn tokens(self: *const AdLog, key: []const u8) []const armada.odf.Token {
        var buf: [64]u8 = undefined;
        if (key.len > buf.len) return &.{};
        return self.layout.get(std.ascii.lowerString(buf[0..key.len], key)) orelse &.{};
    }

    fn number(self: *const AdLog, key: []const u8, fallback: f32) f32 {
        const t = self.tokens(key);
        if (t.len == 0) return fallback;
        return armada.odf.parseFloat(t[0].text) orelse fallback;
    }

    fn rect(self: *const AdLog, key: []const u8) ?ui.Rect {
        const t = self.tokens(key);
        if (t.len < 4) return null;
        var v: [4]f32 = undefined;
        for (&v, t[0..4]) |*x, tok| x.* = armada.odf.parseFloat(tok.text) orelse return null;
        return .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3] };
    }

    fn color(self: *const AdLog, key: []const u8) ?[4]f32 {
        const t = self.tokens(key);
        if (t.len < 3) return null;
        var c: [4]f32 = .{ 0, 0, 0, 1 };
        for (c[0..3], t[0..3]) |*x, tok| x.* = armada.odf.parseFloat(tok.text) orelse return null;
        return c;
    }

    /// The picture named by layout key `key` ("bitmaps\\AdmiralsLog\\.."),
    /// loaded once.
    fn picture(self: *AdLog, key: []const u8) ?*const ui.Texture {
        const t = self.tokens(key);
        if (t.len == 0) return null;
        const gop = self.textures.getOrPut(self.arena.allocator(), t[0].text) catch return null;
        if (!gop.found_existing) gop.value_ptr.* = self.loadPicture(t[0].text);
        if (gop.value_ptr.*) |*tx| return tx;
        return null;
    }

    fn loadPicture(self: *AdLog, raw: []const u8) ?ui.Texture {
        const dir = self.bitmaps_dir orelse return null;
        var buf: [256]u8 = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (i < raw.len and n < buf.len) : (i += 1) {
            if (raw[i] == '\\') {
                // "\\" in the ODF is one separator.
                if (i + 1 < raw.len and raw[i + 1] == '\\') i += 1;
                buf[n] = '/';
            } else buf[n] = raw[i];
            n += 1;
        }
        var path = buf[0..n];
        if (std.ascii.startsWithIgnoreCase(path, "bitmaps/")) path = path[8..];
        return single.loadKeyed(self.gpa, self.io, dir, path);
    }

    fn label(self: *const AdLog, key: []const u8) []const u8 {
        return self.labels.get("admiral_log", key);
    }

    fn text(self: *const AdLog, key: []const u8) []const u8 {
        return self.strings.get(key);
    }

    // ------------------------------------------------------------ scores

    fn stat(self: *const AdLog, s: debrief.Stat, team: i32) f32 {
        return self.report.log.get(s, team);
    }

    fn whole(v: f32) i32 {
        return @intFromFloat(@trunc(v));
    }

    fn is8472(p: play_mod.ReportPlayer) bool {
        return std.ascii.eqlIgnoreCase(p.race, "species8472");
    }

    fn computeScores(self: *const AdLog, p: play_mod.ReportPlayer) Scores {
        const w = self.weights;
        const log = &self.report.log;
        const t = p.team;
        var s: Scores = .{};
        if (log.winner[@intCast(t)]) s.game = whole(w.winners_bonus);
        // MilitaryScreenInformation::CreateStaticLogText: ships, stations
        // and planets, each in whole points.
        const ships = log.sum(t, false);
        s.military = whole(@as(f32, @floatFromInt(ships.built)) * w.ships_built + @as(f32, @floatFromInt(ships.lost)) * w.ships_lost + @as(f32, @floatFromInt(ships.destroyed)) * w.ships_killed);
        const st = log.sum(t, true);
        s.military = whole(@as(f32, @floatFromInt(st.built)) * w.stations_built + @as(f32, @floatFromInt(st.lost)) * w.stations_lost + @as(f32, @floatFromInt(st.destroyed)) * w.stations_killed + @as(f32, @floatFromInt(s.military)));
        s.military = whole(@trunc(self.stat(.planets_lost, t)) * w.planets_lost + @trunc(self.stat(.planets_colonized, t)) * w.planets_colonized + @as(f32, @floatFromInt(s.military)));
        // EconomyScreenInformation::CreateStaticLogText.
        const g = struct {
            fn v(a: *const AdLog, x: debrief.Stat, team: i32) f32 {
                return @trunc(a.stat(x, team));
            }
        }.v;
        if (!is8472(p)) {
            s.economy += whole(g(self, .dilithium_gathered, t) * w.dilithium_gathered + g(self, .dilithium_spent, t) * w.dilithium_spent + g(self, .dilithium_bought, t) * w.dilithium_bought + g(self, .dilithium_sold, t) * w.dilithium_sold);
            s.economy += whole(g(self, .latinum_gathered, t) * w.latinum_gathered + g(self, .latinum_spent, t) * w.latinum_spent);
            s.economy += whole(g(self, .metal_gathered, t) * w.metal_gathered + g(self, .metal_spent, t) * w.metal_spent + g(self, .metal_bought, t) * w.metal_bought + g(self, .metal_sold, t) * w.metal_sold);
        } else {
            s.economy += whole(g(self, .biomatter_gathered, t) * w.biomatter_gathered);
            s.economy += whole(g(self, .biomatter_spent, t) * w.biomatter_spent);
        }
        s.economy += whole(g(self, .trade_profit, t) * w.trade_profit);
        // ScoreScreenInformation: research x 100.
        s.science = whole(self.stat(.research, t) * 100);
        return s;
    }

    /// The text of one cell, as CreateStaticLogText writes it: its parts
    /// ("Killed: 3", "Lost: 1", ...) joined by `sep`, a space on the
    /// screen (where the cell word-wraps) and a tab in Save to text.
    fn cellText(self: *const AdLog, buf: []u8, tab: u8, col: usize, i: usize, sep: u8) []const u8 {
        const p = self.report.players[i];
        const t = p.team;
        const s = self.scores[i];
        var w: std.Io.Writer = .fixed(buf);
        const g = struct {
            fn v(a: *const AdLog, x: debrief.Stat, team: i32) i64 {
                return @intFromFloat(@trunc(a.stat(x, team)));
            }
        }.v;
        var parts: Parts = .{ .w = &w, .sep = sep };
        switch (tab) {
            0 => w.print("{d}", .{switch (col) {
                0 => s.game,
                1 => s.military,
                2 => s.economy,
                3 => s.science,
                else => s.total(),
            }}) catch {},
            1 => switch (col) {
                0 => {
                    const ships = self.report.log.sum(t, false);
                    const ratio: f32 = if (ships.lost > 0) @as(f32, @floatFromInt(ships.destroyed)) / @as(f32, @floatFromInt(ships.lost)) else 0;
                    parts.add("{s}: {d}", .{ self.text("ADLOG_MILITARY_KILLED"), ships.destroyed });
                    parts.add("{s}: {d}", .{ self.text("ADLOG_MILITARY_LOST"), ships.lost });
                    parts.add("{s}: {d:.2}", .{ self.text("ADLOG_MILITARY_RATIO"), ratio });
                    parts.add("{s}: {d}", .{ self.text("ADLOG_MILITARY_BUILT"), ships.built });
                    parts.add("{s}: {d}", .{ self.text("ADLOG_MILITARY_MAX"), g(self, .max_ships, t) });
                },
                1 => {
                    const st = self.report.log.sum(t, true);
                    parts.add("{s}: {d}", .{ self.text("ADLOG_MILITARY_KILLED"), st.destroyed });
                    parts.add("{s}: {d}", .{ self.text("ADLOG_MILITARY_BUILT"), st.built });
                    parts.add("{s}: {d}", .{ self.text("ADLOG_MILITARY_LOST"), st.lost });
                },
                2 => {
                    parts.add("{s}: {d}", .{ self.text("ADLOG_MILITARY_COLONIZED"), g(self, .planets_colonized, t) });
                    parts.add("{s}: {d}", .{ self.text("ADLOG_MILITARY_LOST"), g(self, .planets_lost, t) });
                    parts.add("{s}: {d}", .{ self.text("ADLOG_MILITARY_MAX"), g(self, .max_planets, t) });
                },
                else => w.print("{d}", .{s.military}) catch {},
            },
            2 => {
                const borg_like = is8472(p);
                switch (col) {
                    0 => if (borg_like) w.writeAll("-") catch {} else {
                        parts.add("{s}{d}", .{ self.text("ADLOG_RESOURCE_GATHERED"), g(self, .dilithium_gathered, t) });
                        parts.add("{s}{d}", .{ self.text("ADLOG_RESOURCE_SPENT"), g(self, .dilithium_spent, t) });
                        parts.add("{s}{d}", .{ self.text("ADLOG_RESOURCE_BOUGHT"), g(self, .dilithium_bought, t) });
                        parts.add("{s}{d}", .{ self.text("ADLOG_RESOURCE_SOLD"), g(self, .dilithium_sold, t) });
                    },
                    1 => if (borg_like) w.writeAll("-") catch {} else {
                        parts.add("{s}{d}", .{ self.text("ADLOG_RESOURCE_GATHERED"), g(self, .latinum_gathered, t) });
                        parts.add("{s}{d}", .{ self.text("ADLOG_RESOURCE_SPENT"), g(self, .latinum_spent, t) });
                    },
                    2 => if (borg_like) {
                        parts.add("{s}{d}", .{ self.text("ADLOG_BIOMATTER_CONVERTED"), g(self, .biomatter_gathered, t) });
                        parts.add("{s}{d}", .{ self.text("ADLOG_RESOURCE_SPENT"), g(self, .biomatter_spent, t) });
                    } else {
                        parts.add("{s}{d}", .{ self.text("ADLOG_RESOURCE_GATHERED"), g(self, .metal_gathered, t) });
                        parts.add("{s}{d}", .{ self.text("ADLOG_RESOURCE_SPENT"), g(self, .metal_spent, t) });
                        parts.add("{s}{d}", .{ self.text("ADLOG_RESOURCE_BOUGHT"), g(self, .metal_bought, t) });
                        parts.add("{s}{d}", .{ self.text("ADLOG_RESOURCE_SOLD"), g(self, .metal_sold, t) });
                    },
                    3 => {
                        parts.add("{s}{d}", .{ self.text("ADLOG_CREW_ENLISTED"), g(self, .crew_enlisted, t) });
                        parts.add("{s}{d}", .{ self.text("ADLOG_CREW_ASSIGNED"), g(self, .crew_assigned, t) });
                        parts.add("{s}{d}", .{ self.text("ADLOG_CREW_KILLED"), g(self, .crew_killed, t) });
                    },
                    4 => parts.add("{s}{d}", .{ self.text("ADLOG_TRADE_PROFIT"), g(self, .trade_profit, t) }),
                    else => w.print("{d}", .{s.economy}) catch {},
                }
            },
            else => {},
        }
        return w.buffered();
    }

    // ------------------------------------------------------------ input

    fn tabRect(self: *const AdLog, i: usize) ?ui.Rect {
        var r = self.rect("tabRect1") orelse return null;
        r.x += @as(f32, @floatFromInt(i)) * (r.w + self.number("betweenTabSpace", 0));
        return r;
    }

    fn playerRect(self: *const AdLog, i: usize) ?ui.Rect {
        var r = self.rect("playerButtonRect1") orelse return null;
        r.y += @as(f32, @floatFromInt(i)) * (r.h + self.number("interPlayerHeight", 6));
        return r;
    }

    fn buttonAt(self: *const AdLog, x: f32, y: f32) ?Button {
        for (0..tab_count) |i| if (self.tabRect(i)) |r| if (r.contains(x, y)) return .{ .tab = @intCast(i) };
        for (0..self.report.players.len) |i| if (self.playerRect(i)) |r| if (r.contains(x, y)) return .{ .player = @intCast(i) };
        if (self.rect("saveButtonRect")) |r| if (r.contains(x, y)) return .save;
        if (self.rect("doneButtonRect")) |r| if (r.contains(x, y)) return .done;
        const win = self.rect("dialogWinRect") orelse ui.Rect{ .x = 170, .y = 60, .w = 630, .h = 512 };
        const lx = x - win.x;
        const ly = y - win.y;
        switch (self.tab) {
            5 => {
                const fb = self.rect("shipFilterButtonRect") orelse ui.Rect{ .x = 18, .y = 26, .w = 80, .h = 22 };
                const space = self.number("filterButtonSpace", 10);
                for (0..filter_keys.len) |k| {
                    const r: ui.Rect = .{ .x = fb.x + @as(f32, @floatFromInt(k)) * (fb.w + space), .y = fb.y, .w = fb.w, .h = fb.h };
                    if (r.contains(lx, ly)) return .{ .filter = @intCast(k) };
                }
            },
            6 => {
                const button = self.rect("sortButtonRect") orelse ui.Rect{ .x = 0, .y = 0, .w = 116, .h = 34 };
                for (build_columns, 0..) |c, k| {
                    const hr = self.rect(c.rect) orelse continue;
                    const r: ui.Rect = .{ .x = self.number(c.x, hr.x), .y = hr.y, .w = button.w, .h = button.h };
                    if (r.contains(lx, ly)) return .{ .sort = @intCast(k) };
                }
            },
            else => {},
        }
        const prefix: []const u8 = switch (self.tab) {
            4 => "battles",
            5 => "ships",
            6 => "build",
            else => return null,
        };
        var kb: [48]u8 = undefined;
        if (self.rect(std.fmt.bufPrint(&kb, "{s}ArrowUpRect", .{prefix}) catch return null)) |r| if (r.contains(lx, ly)) return .scroll_up;
        if (self.rect(std.fmt.bufPrint(&kb, "{s}ArrowDownRect", .{prefix}) catch return null)) |r| if (r.contains(lx, ly)) return .scroll_down;
        return null;
    }

    /// Scrolls the current list by `rows` (mouse wheel: negative is up).
    pub fn scrollBy(self: *AdLog, rows: i32) void {
        const s = &self.scroll[self.tab];
        if (rows < 0) s.* -|= @intCast(-rows) else s.* += @intCast(rows);
        s.* = @min(s.*, 500);
    }

    fn play(self: *AdLog, name: []const u8) void {
        if (self.audio) |a| a.playTagged(name, self.button_gain, 0, -1);
    }

    pub fn wheel(self: *AdLog, _: f32, dy: f32) void {
        self.scrollBy(screen.rows(dy));
    }

    /// Escape or Enter: Done.
    pub fn keyDown(_: *AdLog, k: screen.Key) Result {
        if (k.repeat) return .none;
        return if (k.code == .escape or k.code == .enter) .done else .none;
    }

    pub fn mouseMove(self: *AdLog, x: f32, y: f32) void {
        const was = self.hover;
        self.hover = self.buttonAt(x, y);
        if (self.hover) |b| if (was == null or !std.meta.eql(was.?, b)) self.play("cornron.wav");
    }

    pub fn mouseDown(self: *AdLog, x: f32, y: f32) void {
        self.pressed = self.buttonAt(x, y);
        if (self.pressed != null) self.play("cornrclk.wav");
    }

    pub fn mouseUp(self: *AdLog, x: f32, y: f32) Result {
        const p = self.pressed orelse return .none;
        self.pressed = null;
        const b = self.buttonAt(x, y) orelse return .none;
        if (!std.meta.eql(p, b)) return .none;
        switch (b) {
            .tab => |i| self.tab = i,
            .player => |i| {
                self.player = i;
                self.scroll = @splat(0);
            },
            .save => self.saveText(),
            .done => return .done,
            .filter => |k| {
                self.filter = k;
                self.scroll[5] = 0;
            },
            // A second click on the same column reverses the order.
            .sort => |k| self.sort = .{ .column = k, .descending = if (self.sort.column == k) !self.sort.descending else false },
            .scroll_up => self.scrollBy(-1),
            .scroll_down => self.scrollBy(1),
        }
        return .none;
    }

    // ------------------------------------------------------------ drawing

    pub fn draw(self: *AdLog, u: *const ui.Ui, _: screen.Frame) void {
        if (self.picture("adLogBG")) |t| u.drawAt(t, 0, 0);
        const win = self.rect("dialogWinRect") orelse ui.Rect{ .x = 170, .y = 60, .w = 630, .h = 512 };
        var key_buf: [32]u8 = undefined;
        if (self.picture(std.fmt.bufPrint(&key_buf, "background_{d}", .{self.tab}) catch "")) |t| u.drawAt(t, win.x, win.y);
        for (0..tab_count) |i| {
            const r = self.tabRect(i) orelse break;
            const key = std.fmt.bufPrint(&key_buf, "{s}{d}", .{ if (self.tab == i) "tabBmpH_" else "tabBmp_", i }) catch continue;
            if (self.picture(key)) |t| u.draw(t, r, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
            self.hud.textCentered(u, button_size, r, self.button_text, self.text(tab_keys[i]));
        }
        for (self.report.players, 0..) |p, i| self.drawPlayer(u, p, i);
        self.drawMenuButton(u, "saveButtonRect", "saveBmp", "saveBmpH", .save, "ADLOG_SAVE");
        self.drawMenuButton(u, "doneButtonRect", "doneBmp", "doneBmpH", .done, "ADLOG_DONE");
        if (self.save_message.len > 0) self.hud.text(u, economy_size, 175, 578, self.button_text, self.save_message);
        switch (self.tab) {
            0 => self.drawTable(u, win, &score_columns),
            1 => self.drawTable(u, win, &military_columns),
            2 => self.drawTable(u, win, &economy_columns),
            3 => self.drawTimeline(u, win),
            4 => self.drawBattles(u, win),
            5 => self.drawShips(u, win),
            6 => self.drawBuild(u, win),
            7 => self.drawTally(u, win),
            else => {},
        }
    }

    // ------------------------------------------------------------ records

    /// g_current_stardate after `tick` game cycles (advanceStardate).
    fn stardateAt(self: *const AdLog, tick: u64) f32 {
        return advanceStardate(self.startStardate(), sim.dt * self.stardate_rate, tick);
    }

    fn startStardate(self: *const AdLog) f32 {
        return self.report.stardate orelse self.initial_stardate;
    }

    fn selectedTeam(self: *const AdLog) i32 {
        if (self.report.players.len == 0) return 1;
        return self.report.players[@min(self.player, self.report.players.len - 1)].team;
    }

    fn playerOf(self: *const AdLog, team: i32) ?play_mod.ReportPlayer {
        for (self.report.players) |p| if (p.team == team) return p;
        return null;
    }

    fn teamName(self: *const AdLog, team: i32) []const u8 {
        const p = self.playerOf(team) orelse return self.text("Unallied");
        return if (p.name.len > 0) p.name else self.text("Unallied");
    }

    fn teamRace(self: *const AdLog, team: i32) []const u8 {
        const p = self.playerOf(team) orelse return "";
        return p.race;
    }

    /// GetTeamStatusString: the local player counts as an ally.
    fn relationText(self: *const AdLog, p: play_mod.ReportPlayer) []const u8 {
        return switch (p.relation) {
            .self, .ally => self.text("ADLOG_ALLY_LABEL"),
            .neutral => self.text("ADLOG_NEUTRAL_LABEL"),
            .enemy => self.text("ADLOG_ENEMY_LABEL"),
        };
    }

    /// "USS Mathias (Akira Class)"; an unnamed craft shows " (Pulse
    /// Cannon)", as in the original.
    fn craftTitle(buf: []u8, r: debrief.Craft) []const u8 {
        return std.fmt.bufPrint(buf, "{s} ({s})", .{ r.name, r.unit_name }) catch "";
    }

    /// The name used in battles and history lines: the craft's own, else
    /// its unit name ("Energy Cannon").
    fn shownName(r: debrief.Craft) []const u8 {
        return if (r.name.len > 0) r.name else r.unit_name;
    }

    /// The selected player's Build rows (BuildScreenInfo::FillInData):
    /// one per unit type, with when the first joined, how many joined and
    /// how many were lost. With `all`, as Save to text writes them: first
    /// the enemy unit types the player destroyed, none built.
    fn buildRows(self: *const AdLog, a: Allocator, team: i32, all: bool) []BuildRow {
        var rows: std.ArrayList(BuildRow) = .empty;
        for (self.report.log.records.items) |r| {
            if (r.team != team) continue;
            const row = for (rows.items) |*x| {
                if (std.mem.eql(u8, x.unit, r.unit_name)) break x;
            } else blk: {
                rows.append(a, .{ .unit = r.unit_name, .first = r.tick, .built = 0, .lost = 0 }) catch return rows.items;
                break :blk &rows.items[rows.items.len - 1];
            };
            row.built += 1;
            row.first = @min(row.first, r.tick);
            if (r.end) |e| switch (e.kind) {
                .destroyed, .taken, .salvaged => row.lost += 1,
                .recycled => {},
            };
        }
        if (all) {
            var others: std.ArrayList(BuildRow) = .empty;
            const log = &self.report.log;
            for (log.defeats.items) |d| {
                if (log.records.items[d.by].team != team) continue;
                const unit = log.records.items[d.victim].unit_name;
                const known = for (rows.items) |x| {
                    if (std.mem.eql(u8, x.unit, unit)) break true;
                } else for (others.items) |x| {
                    if (std.mem.eql(u8, x.unit, unit)) break true;
                } else false;
                if (!known) others.append(a, .{ .unit = unit, .first = 0, .built = 0, .lost = 0 }) catch {};
            }
            others.appendSlice(a, rows.items) catch {};
            return others.items;
        }
        const Ctx = struct { column: u8, descending: bool };
        std.mem.sort(BuildRow, rows.items, Ctx{ .column = self.sort.column, .descending = self.sort.descending }, struct {
            fn lessThan(c: Ctx, x: BuildRow, y: BuildRow) bool {
                const lt = switch (c.column) {
                    0 => std.ascii.lessThanIgnoreCase(x.unit, y.unit),
                    1 => x.first < y.first,
                    2 => x.built < y.built,
                    else => x.lost < y.lost,
                };
                const gt = switch (c.column) {
                    0 => std.ascii.lessThanIgnoreCase(y.unit, x.unit),
                    1 => y.first < x.first,
                    2 => y.built < x.built,
                    else => y.lost < x.lost,
                };
                return if (c.descending) gt else lt;
            }
        }.lessThan);
        return rows.items;
    }

    /// "+0.0": a Build row's first stardate after the game's start; a type
    /// never built shows "+-54522.2" (0 less the start), as the original's
    /// Save to text does.
    fn buildFirst(self: *const AdLog, a: Allocator, row: BuildRow) []const u8 {
        const first: f32 = if (row.built > 0) self.stardateAt(row.first) else 0;
        return std.fmt.allocPrint(a, "+{d:.1}", .{first - self.startStardate()}) catch "";
    }

    /// The team's crafts that pass the Ships filter, in the original's
    /// order: by unit name, then by kills (fewest first), then by name.
    fn shipRecords(self: *const AdLog, a: Allocator, team: i32, filter: u8) []u32 {
        const log = &self.report.log;
        var out: std.ArrayList(u32) = .empty;
        for (log.records.items, 0..) |r, i| {
            if (r.team != team or !inFilter(filter, r.class)) continue;
            out.append(a, @intCast(i)) catch break;
        }
        const kills = a.alloc(u32, log.records.items.len) catch return out.items;
        @memset(kills, 0);
        for (log.defeats.items) |d| kills[d.by] += 1;
        const Ctx = struct { log: *const debrief.Log, kills: []const u32 };
        std.mem.sort(u32, out.items, Ctx{ .log = log, .kills = kills }, struct {
            fn lessThan(c: Ctx, x: u32, y: u32) bool {
                const rx = c.log.records.items[x];
                const ry = c.log.records.items[y];
                const o = std.ascii.orderIgnoreCase(rx.unit_name, ry.unit_name);
                if (o != .eq) return o == .lt;
                if (c.kills[x] != c.kills[y]) return c.kills[x] < c.kills[y];
                return std.ascii.lessThanIgnoreCase(rx.name, ry.name);
            }
        }.lessThan);
        return out.items;
    }

    /// The records of one craft, in order: a capture ends one record and
    /// begins the next (same entity).
    fn chainOf(self: *const AdLog, a: Allocator, index: u32) []u32 {
        const log = &self.report.log;
        const entity = log.records.items[index].entity;
        var out: std.ArrayList(u32) = .empty;
        for (log.records.items, 0..) |r, i| if (r.entity == entity) out.append(a, @intCast(i)) catch break;
        return out.items;
    }

    /// "(Akira Class, Player)": a craft's unit name and owner.
    fn ownerNote(self: *const AdLog, a: Allocator, r: debrief.Craft) []const u8 {
        return std.fmt.allocPrint(a, "({s}, {s})", .{ r.unit_name, self.teamName(r.team) }) catch "";
    }

    /// A ship's history (ShipsScreenInformation::CreateStaticLogText):
    /// the title, then "stardate<tab>event", with "<tab>(class, owner)"
    /// after a craft named in it. A captured craft's history runs on
    /// through each owner (a blank line, then "Taken by ..."), and both
    /// owners list it.
    fn shipLines(self: *const AdLog, a: Allocator, index: u32) [][]const u8 {
        const log = &self.report.log;
        const chain = self.chainOf(a, index);
        var lines: std.ArrayList([]const u8) = .empty;
        var buf: [160]u8 = undefined;
        lines.append(a, a.dupe(u8, craftTitle(&buf, log.records.items[index])) catch "") catch {};
        const Event = struct { tick: u64, line: []const u8 };
        for (chain, 0..) |ri, k| {
            const r = log.records.items[ri];
            if (k == 0) {
                const word = if (std.ascii.eqlIgnoreCase(self.teamRace(r.team), "borg")) self.text("ADM_ASSEMBLED") else self.text("ADM_COMMISSIONED");
                lines.append(a, std.fmt.allocPrint(a, "{d:.1}\t{s} ({s})", .{ self.stardateAt(r.tick), word, self.teamName(r.team) }) catch "") catch {};
            } else {
                const word = if (std.ascii.eqlIgnoreCase(self.teamRace(r.team), "borg")) self.text("ADM_ASSIM_BY") else self.text("ADM_TAKEN_BY");
                lines.append(a, "") catch {};
                lines.append(a, std.fmt.allocPrint(a, "{d:.1}\t{s} {s}", .{ self.stardateAt(r.tick), word, self.teamName(r.team) }) catch "") catch {};
            }
            var events: std.ArrayList(Event) = .empty;
            for (log.fleets.items) |f| {
                if (f.record != ri) continue;
                events.append(a, .{ .tick = f.tick, .line = std.fmt.allocPrint(a, "{d:.1}\t{s} {d}", .{ self.stardateAt(f.tick), self.text("ADM_ENTERED_FLEET"), f.group }) catch "" }) catch {};
            }
            for (log.defeats.items) |d| {
                if (d.by != ri) continue;
                const v = log.records.items[d.victim];
                events.append(a, .{ .tick = d.tick, .line = std.fmt.allocPrint(a, "{d:.1}\t{s} {s}\t{s}", .{ self.stardateAt(d.tick), self.text("ADM_DEFEATED"), shownName(v), self.ownerNote(a, v) }) catch "" }) catch {};
            }
            std.mem.sort(Event, events.items, {}, struct {
                fn lessThan(_: void, x: Event, y: Event) bool {
                    return x.tick < y.tick;
                }
            }.lessThan);
            for (events.items) |e| lines.append(a, e.line) catch {};
        }
        const last = log.records.items[chain[chain.len - 1]];
        if (last.end) |e| {
            const sd = self.stardateAt(e.tick);
            const line: []const u8 = switch (e.kind) {
                .destroyed => |by| if (by) |k|
                    std.fmt.allocPrint(a, "{d:.1}\t{s} {s}\t{s}", .{ sd, self.text("ADM_DESTROYED_BY"), shownName(log.records.items[k]), self.ownerNote(a, log.records.items[k]) }) catch ""
                else
                    std.fmt.allocPrint(a, "{d:.1}\t{s} {s}", .{ sd, self.text("ADM_DESTROYED_BY"), self.text("ADM_UNKNOWN") }) catch "",
                .recycled => std.fmt.allocPrint(a, "{d:.1}\t{s}", .{ sd, self.text("ADM_RECYCLED") }) catch "",
                .salvaged => std.fmt.allocPrint(a, "{d:.1}\t{s}", .{ sd, self.text("ADM_SALVAGED") }) catch "",
                // The next record carries the capture.
                .taken => "",
            };
            if (line.len > 0) lines.append(a, line) catch {};
        }
        return lines.items;
    }

    // ------------------------------------------------------------ screens

    fn within(win: ui.Rect, r: ui.Rect) ui.Rect {
        return .{ .x = win.x + r.x, .y = win.y + r.y, .w = r.w, .h = r.h };
    }

    fn drawButtonBitmap(self: *AdLog, u: *const ui.Ui, r: ui.Rect, normal: []const u8, down: []const u8, pressed: bool, text_s: []const u8) void {
        if (self.picture(if (pressed) down else normal)) |t| u.draw(t, r, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        self.drawWrapped(u, .{ .x = r.x, .y = r.y + 2, .w = r.w, .h = r.h }, self.button_text, text_s, button_size, button_size + 4);
    }

    fn scrollButtons(self: *AdLog, u: *const ui.Ui, win: ui.Rect, prefix: []const u8) void {
        var kb: [48]u8 = undefined;
        if (self.rect(std.fmt.bufPrint(&kb, "{s}ArrowUpRect", .{prefix}) catch return)) |r| {
            const down = if (self.pressed) |p| p == .scroll_up else false;
            if (self.picture(if (down) "SCROLL_UP_BUTTON_DOWN" else "SCROLL_UP_BUTTON_NORMAL")) |t| u.draw(t, within(win, r), .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        }
        if (self.rect(std.fmt.bufPrint(&kb, "{s}ArrowDownRect", .{prefix}) catch return)) |r| {
            const down = if (self.pressed) |p| p == .scroll_down else false;
            if (self.picture(if (down) "SCROLL_DOWN_BUTTON_DOWN" else "SCROLL_DOWN_BUTTON_NORMAL")) |t| u.draw(t, within(win, r), .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        }
        if (self.rect(std.fmt.bufPrint(&kb, "{s}ScrollAreaRect", .{prefix}) catch return)) |r| {
            if (self.picture("SCROLL_TAB_NORMAL")) |t| u.draw(t, .{ .x = win.x + r.x, .y = win.y + r.y, .w = self.number("SCROLL_TAB_WIDTH", 20), .h = self.number("SCROLL_TAB_HEIGHT", 20) }, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        }
    }

    /// The Build screen: a sort button per column (the stardate's shows
    /// the game's first stardate), then a row per unit type.
    fn drawBuild(self: *AdLog, u: *const ui.Ui, win: ui.Rect) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const button = self.rect("sortButtonRect") orelse ui.Rect{ .x = 0, .y = 0, .w = 116, .h = 34 };
        for (build_columns, 0..) |c, k| {
            const hr = self.rect(c.rect) orelse continue;
            const r: ui.Rect = .{ .x = win.x + self.number(c.x, hr.x), .y = win.y + hr.y, .w = button.w, .h = button.h };
            const label_text = if (k == 1) std.fmt.allocPrint(a, "{s} {d:.1}", .{ self.label(c.label), self.startStardate() }) catch "" else self.label(c.label);
            const pressed = if (self.pressed) |p| std.meta.eql(p, Button{ .sort = @intCast(k) }) else false;
            self.drawButtonBitmap(u, r, "sortButton", "sortButtonH", pressed or self.sort.column == k, label_text);
        }
        const rows = self.buildRows(a, self.selectedTeam(), false);
        const first = self.rect("ship1ClassData") orelse ui.Rect{ .x = 14, .y = 60, .w = 118, .h = 35 };
        const bottom = self.number("bottomY", 500);
        var y = win.y + first.y;
        for (rows[@min(self.scroll[6], rows.len)..]) |row| {
            if (y + first.h > win.y + bottom) break;
            const cells = [4][]const u8{
                row.unit,
                self.buildFirst(a, row),
                std.fmt.allocPrint(a, "{d}", .{row.built}) catch "",
                std.fmt.allocPrint(a, "{d}", .{row.lost}) catch "",
            };
            for (build_columns, cells) |c, cell| {
                const hr = self.rect(c.rect) orelse continue;
                self.hud.textCentered(u, cell_size, .{ .x = win.x + hr.x, .y = y, .w = hr.w, .h = cell_size + 4 }, .{ 1, 1, 1, 1 }, cell);
            }
            y += first.h;
        }
        self.scrollButtons(u, win, "build");
    }

    /// The Tally screen: the effectiveness summary, then built, lost,
    /// kills with and destroyed per ship class, in alphabetical order.
    fn drawTally(self: *AdLog, u: *const ui.Ui, win: ui.Rect) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const team = self.selectedTeam();
        if (self.rect("tallyEffectivenessRect")) |er| {
            const lines = self.effectiveness(a, team);
            var y = win.y + er.y;
            for (lines) |line| {
                self.hud.text(u, cell_size, win.x + er.x, y, self.general_text, line);
                y += cell_line;
            }
        }
        for (tally_columns) |c| {
            const r = self.rect(c.rect) orelse continue;
            self.drawWrapped(u, .{ .x = win.x + r.x, .y = win.y + r.y + 2, .w = r.w, .h = r.h }, self.general_text, self.label(c.label), header_size, header_size + 4);
        }
        const first = self.rect("tally1Data") orelse ui.Rect{ .x = 11, .y = 230, .w = 155, .h = 20 };
        const ti: usize = if (team >= 0 and team < debrief.max_teams) @intCast(team) else 0;
        var y = win.y + first.y;
        for (alphabetical_classes) |cls| {
            const t = self.report.log.tally[ti][cls];
            var name_buf: [24]u8 = undefined;
            const raw = debrief.class_names[cls];
            @memcpy(name_buf[0..raw.len], raw);
            name_buf[0] = std.ascii.toUpper(name_buf[0]);
            const cells = [5][]const u8{
                name_buf[0..raw.len],
                std.fmt.allocPrint(a, "{d}", .{t.built}) catch "",
                std.fmt.allocPrint(a, "{d}", .{t.lost}) catch "",
                std.fmt.allocPrint(a, "{d}", .{t.kills}) catch "",
                std.fmt.allocPrint(a, "{d}", .{t.destroyed}) catch "",
            };
            for (tally_columns, cells) |c, cell| {
                const hr = self.rect(c.rect) orelse continue;
                self.hud.textCentered(u, cell_size, .{ .x = win.x + hr.x, .y = y, .w = hr.w, .h = first.h }, .{ 1, 1, 1, 1 }, cell);
            }
            y += first.h;
        }
    }

    /// TallyScreenInfo's summary (GetMostEffective, GetLeastEffective,
    /// ...AgainstTeam). Per unit type: the value (GetCraftCost) of the
    /// crafts it destroyed, over its cost times the number built.
    /// - The player's own: types it built, not stations nor shipType "N";
    ///   the most effective is the highest rating, the least the lowest
    ///   (0 counts).
    /// - Used against the player: every owner's rating against this
    ///   player, summed; shipType "N" left out, stations kept; only
    ///   ratings above 0.
    /// On equal ratings the first type wins.
    fn effectiveness(self: *const AdLog, a: Allocator, team: i32) [][]const u8 {
        const log = &self.report.log;
        const n = debrief.max_teams;
        const Rating = struct {
            unit: []const u8,
            cost: f32,
            station: bool,
            noncombat: bool,
            built: [n]u32 = @splat(0),
            /// Value destroyed, by owner team and victim team.
            destroyed: [n][n]f32 = @splat(@splat(0)),
        };
        var types: std.StringArrayHashMapUnmanaged(Rating) = .empty;
        for (log.records.items) |r| {
            const g = types.getOrPut(a, r.odf) catch continue;
            if (!g.found_existing) g.value_ptr.* = .{ .unit = r.unit_name, .cost = r.cost, .station = r.station, .noncombat = r.noncombat };
            if (r.team >= 0 and r.team < n) g.value_ptr.built[@intCast(r.team)] += 1;
        }
        for (log.defeats.items) |d| {
            const by = log.records.items[d.by];
            const victim = log.records.items[d.victim];
            if (by.team < 0 or by.team >= n or victim.team < 0 or victim.team >= n) continue;
            const x = types.getPtr(by.odf) orelse continue;
            x.destroyed[@intCast(by.team)][@intCast(victim.team)] += victim.cost;
        }
        const t: usize = if (team >= 0 and team < n) @intCast(team) else return &.{};
        var most: ?[]const u8 = null;
        var least: ?[]const u8 = null;
        var most_v: f32 = -1;
        var least_v: f32 = 100;
        var most_against: ?[]const u8 = null;
        var least_against: ?[]const u8 = null;
        var most_against_v: f32 = -1;
        var least_against_v: f32 = 100;
        for (types.values()) |x| {
            if (x.noncombat) continue;
            if (!x.station and x.built[t] > 0) {
                var sum: f32 = 0;
                for (x.destroyed[t]) |v| sum += v;
                const worth = x.cost * @as(f32, @floatFromInt(x.built[t]));
                const v: f32 = if (worth > 0) sum / worth else 0;
                if (v > most_v) {
                    most_v = v;
                    most = x.unit;
                }
                if (v < least_v) {
                    least_v = v;
                    least = x.unit;
                }
            }
            var v: f32 = 0;
            for (0..n) |j| {
                if (x.built[j] == 0) continue;
                const worth = x.cost * @as(f32, @floatFromInt(x.built[j]));
                if (worth > 0) v += x.destroyed[j][t] / worth;
            }
            if (v > 0 and v > most_against_v) {
                most_against_v = v;
                most_against = x.unit;
            }
            if (v > 0 and v < least_against_v) {
                least_against_v = v;
                least_against = x.unit;
            }
        }
        var lines: std.ArrayList([]const u8) = .empty;
        const name = self.teamName(team);
        const rating = self.text("ADLOG_EFFECTIVENESS_RATING");
        const Line = struct { unit: ?[]const u8, v: f32, key: []const u8 };
        for ([_][3]Line{
            .{ .{ .unit = most, .v = most_v, .key = "ADLOG_MOST_EFFECTIVE" }, .{ .unit = least, .v = least_v, .key = "ADLOG_LEAST_EFFECTIVE" }, .{ .unit = null, .v = 0, .key = "ADLOG_NONE_EFFECTIVE" } },
            .{ .{ .unit = most_against, .v = most_against_v, .key = "ADLOG_MOST_EFFECTIVE_AGAINST" }, .{ .unit = least_against, .v = least_against_v, .key = "ADLOG_LEAST_EFFECTIVE_AGAINST" }, .{ .unit = null, .v = 0, .key = "ADLOG_NONE_EFFECTIVE_AGAINST" } },
        }) |set| {
            if (set[0].unit == null) {
                lines.append(a, fill(a, self.text(set[2].key), name)) catch {};
                continue;
            }
            for (set[0..2]) |l| {
                const unit = l.unit orelse continue;
                lines.append(a, std.fmt.allocPrint(a, "{s}: {s}", .{ fill(a, self.text(l.key), name), unit }) catch "") catch {};
                lines.append(a, std.fmt.allocPrint(a, "    {s}: {d:.2}", .{ rating, l.v }) catch "") catch {};
            }
        }
        return lines.items;
    }

    /// The Ships screen: filter buttons, then per craft its picture
    /// (ShipImages\<odf>.bmp) and its history, divided by thin bars. A
    /// history line shows the stardate, the event a little right of it,
    /// and the "(class, owner)" note on a line of its own below.
    fn drawShips(self: *AdLog, u: *const ui.Ui, win: ui.Rect) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const fb = self.rect("shipFilterButtonRect") orelse ui.Rect{ .x = 18, .y = 26, .w = 80, .h = 22 };
        const space = self.number("filterButtonSpace", 10);
        for (filter_keys, 0..) |key, k| {
            const r: ui.Rect = .{ .x = win.x + fb.x + @as(f32, @floatFromInt(k)) * (fb.w + space), .y = win.y + fb.y, .w = fb.w, .h = fb.h };
            const pressed = if (self.pressed) |p| std.meta.eql(p, Button{ .filter = @intCast(k) }) else false;
            if (self.picture(if (pressed or self.filter == k) "filterButtonH" else "filterButton")) |t| u.draw(t, r, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
            self.hud.textCentered(u, button_size, r, self.button_text, self.text(key));
        }
        const image = self.rect("ship1Image") orelse ui.Rect{ .x = 11, .y = 75, .w = 220, .h = 300 };
        const data = self.rect("ship1Data") orelse ui.Rect{ .x = 245, .y = 75, .w = 365, .h = 20 };
        const bottom = win.y + self.number("bottomY", 500);
        const bar_h = self.number("barHeight", 2);
        // Screenshots: the event 72 px right of the stardate, the note 66.
        const event_x: f32 = 72;
        const note_x: f32 = 66;
        var y = win.y + image.y;
        const records = self.shipRecords(a, self.selectedTeam(), self.filter);
        for (records[@min(self.scroll[5], records.len)..]) |index| {
            if (y >= bottom) break;
            const r = self.report.log.records.items[index];
            const lines = self.shipLines(a, index);
            var rows: usize = 0;
            for (lines) |line| rows += if (std.mem.count(u8, line, "\t") >= 2) 2 else 1;
            var h: f32 = @as(f32, @floatFromInt(rows)) * data.h + 8;
            if (self.shipImage(r.odf)) |t| {
                const shown = @min(t.height, bottom - y);
                u.draw(t, .{ .x = win.x + image.x, .y = y, .w = @min(t.width, image.w), .h = shown }, .{ .x = 0, .y = 0, .w = @min(t.width, image.w), .h = shown }, .{ 1, 1, 1, 1 });
                h = @max(h, t.height);
            }
            var ly = y + 4;
            const x = win.x + data.x;
            for (lines) |line| {
                if (ly + data.h > bottom) break;
                var it = std.mem.splitScalar(u8, line, '\t');
                const first = it.next() orelse "";
                const event = it.next();
                const note = it.next();
                self.hud.text(u, cell_size, x, ly, .{ 1, 1, 1, 1 }, first);
                if (event) |e| self.hud.text(u, cell_size, x + event_x, ly, .{ 1, 1, 1, 1 }, e);
                ly += data.h;
                if (note) |n| {
                    if (ly + data.h > bottom) break;
                    self.hud.text(u, cell_size, x + note_x, ly, .{ 1, 1, 1, 1 }, n);
                    ly += data.h;
                }
            }
            y += h;
            if (y < bottom) if (self.picture("individualBarThin")) |t| u.draw(t, .{ .x = win.x + image.x, .y = y, .w = data.x + data.w - image.x, .h = bar_h }, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
            y += bar_h;
        }
        self.scrollButtons(u, win, "ships");
    }

    /// The picture of a craft type (ShipImageManager: AdmiralsLog\
    /// ShipImages\<odf>.bmp), loaded once.
    fn shipImage(self: *AdLog, odf: []const u8) ?*const ui.Texture {
        var kb: [96]u8 = undefined;
        const key = std.fmt.bufPrint(&kb, "AdmiralsLog\\ShipImages\\{s}.bmp", .{odf}) catch return null;
        const owned = self.arena.allocator().dupe(u8, key) catch return null;
        const gop = self.textures.getOrPut(self.arena.allocator(), owned) catch return null;
        if (!gop.found_existing) gop.value_ptr.* = self.loadPicture(owned);
        if (gop.value_ptr.*) |*tx| return tx;
        return null;
    }

    // ------------------------------------------------------------ step 3

    /// "The 1st Battle of Vega" (ADLOG_BATTLE_TITLE with the ordinal
    /// suffixes).
    fn battleTitle(self: *const AdLog, a: Allocator, b: debrief.Battle) []const u8 {
        const format = self.text("ADLOG_BATTLE_TITLE");
        // "The %d%s Battle of %s"
        const num = std.fmt.allocPrint(a, "{d}", .{b.number}) catch "";
        const one = replaceFirst(a, format, "%d", num);
        const two = replaceFirst(a, one, "%s", self.suffix(b.number));
        return replaceFirst(a, two, "%s", self.text(b.place));
    }

    /// BattlesScreenInfo::GetIndexSuffix: "st", "nd", "rd", "th".
    fn suffix(self: *const AdLog, n: u32) []const u8 {
        return self.text(if (n % 100 >= 11 and n % 100 <= 13) "ADLOG_DEFAULT_SUFFIX" else switch (n % 10) {
            1 => "ADLOG_FIRST_SUFFIX",
            2 => "ADLOG_SECOND_SUFFIX",
            3 => "ADLOG_THIRD_SUFFIX",
            else => "ADLOG_DEFAULT_SUFFIX",
        });
    }

    fn allied(self: *const AdLog, team: i32, other: i32) bool {
        if (team == other) return true;
        if (team != 1) return false;
        for (self.report.players) |p| if (p.team == other) return p.relation == .ally;
        return false;
    }

    /// BattleData::IsDateDuringBattle: from its start to its end, or on
    /// while it runs. By stardate, so with a stardate that never moves
    /// (advanceStardate) every craft lost in the game counts as lost in
    /// every battle it fought, as in the original's logs.
    fn duringBattle(self: *const AdLog, b: debrief.Battle, tick: u64) bool {
        const sd = self.stardateAt(tick);
        if (sd < self.stardateAt(b.start)) return false;
        return !b.closed or sd <= self.stardateAt(b.end);
    }

    const BattleText = struct { title: []const u8, fleets: []const u8, allies: []const u8, enemies: []const u8 };

    /// One battle's cells as seen by `team` (BattleScreenData and
    /// BattlesScreenInfo's createFleetText / createShipText), or null if
    /// the team was not in it.
    /// - Title: the name, "start - end" (no end while it runs) and the
    ///   result.
    /// - Fleets: per player with fleets there, "Name:" and "Federation
    ///   2nd Fleet" lines.
    /// - Allied and enemy ships: per player, "Name:" and the ships ("name
    ///   ...LOST" if lost during the battle, then "     (class)"), in
    ///   entity order.
    /// - Result: the value of the crafts each side lost; less than 100
    ///   apart is a draw.
    fn battleText(self: *const AdLog, a: Allocator, bi: u32, team: i32) ?BattleText {
        const log = &self.report.log;
        const b = log.battles.items[bi];
        var ships: std.ArrayList(u32) = .empty;
        var mine = false;
        for (log.battle_ships.items) |s| {
            if (s.battle != bi) continue;
            if (log.records.items[s.record].team == team) mine = true;
            ships.append(a, s.record) catch {};
        }
        if (!mine) return null;
        std.mem.sort(u32, ships.items, log, struct {
            fn lessThan(l: *const debrief.Log, x: u32, y: u32) bool {
                const ex = l.records.items[x].entity;
                const ey = l.records.items[y].entity;
                return if (ex != ey) ex < ey else x < y;
            }
        }.lessThan);
        var allies: std.ArrayList(u8) = .empty;
        var enemies: std.ArrayList(u8) = .empty;
        var own_lost: f32 = 0;
        var enemy_lost: f32 = 0;
        for (self.report.players) |p| {
            var list: std.ArrayList(u8) = .empty;
            const enemy = !self.allied(team, p.team);
            for (ships.items) |ri| {
                const r = log.records.items[ri];
                if (r.team != p.team) continue;
                const lost = if (r.end) |e| self.duringBattle(b, e.tick) else false;
                if (lost) {
                    if (enemy) enemy_lost += r.cost else own_lost += r.cost;
                }
                list.print(a, "{s}{s}\n     ({s})\n", .{ shownName(r), if (lost) self.text("ADLOG_SHIPS_LOST") else "", r.unit_name }) catch {};
            }
            if (list.items.len == 0) continue;
            (if (enemy) &enemies else &allies).print(a, "{s}:\n{s}\n", .{ self.teamName(p.team), list.items }) catch {};
        }
        var fleets: std.ArrayList(u8) = .empty;
        for (self.report.players) |p| {
            var list: std.ArrayList(u8) = .empty;
            for (log.battle_fleets.items) |f| {
                if (f.battle != bi or f.team != p.team) continue;
                list.print(a, "{s} {d}{s} Fleet\n", .{ raceName(p.race), f.group, self.suffix(f.group) }) catch {};
            }
            if (list.items.len > 0) fleets.print(a, "{s}:\n{s}\n", .{ self.teamName(p.team), list.items }) catch {};
        }
        const result = if (@abs(enemy_lost - own_lost) < 100) "ADLOG_BATTLE_DRAW" else if (enemy_lost < own_lost) "ADLOG_BATTLE_DEFEAT" else "ADLOG_BATTLE_VICTORY";
        const end = if (b.closed) std.fmt.allocPrint(a, "{d:.1}", .{self.stardateAt(b.end)}) catch "" else "";
        const title = std.fmt.allocPrint(a, "{s}\n{d:.1} - {s}\n{s}", .{ self.battleTitle(a, b), self.stardateAt(b.start), end, self.text(result) }) catch "";
        return .{ .title = title, .fleets = fleets.items, .allies = allies.items, .enemies = enemies.items };
    }

    /// Draws (or with `paint` false only measures) a cell's lines from the
    /// left of `r`, word-wrapped, leading spaces as an indent; the number
    /// of rows used.
    fn cellLines(self: *AdLog, u: *const ui.Ui, r: ui.Rect, y0: f32, bottom: f32, cell: []const u8, paint: bool) usize {
        var rows: usize = 0;
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, cell, "\n"), '\n');
        while (it.next()) |raw| {
            const trimmed = std.mem.trimStart(u8, raw, " ");
            const indent: f32 = if (trimmed.len < raw.len) 14 else 0;
            var rest = trimmed;
            if (rest.len == 0) {
                rows += 1;
                continue;
            }
            while (rest.len > 0) {
                var end: usize = 0;
                var i: usize = 0;
                while (i <= rest.len) : (i += 1) {
                    if (i == rest.len or rest[i] == ' ') {
                        if (end > 0 and self.hud.textWidth(economy_size, rest[0..i]) > r.w - indent - 4) break;
                        end = i;
                    }
                }
                if (end == 0) end = rest.len;
                const y = y0 + @as(f32, @floatFromInt(rows)) * economy_line;
                if (paint and y + economy_line <= bottom) self.hud.text(u, economy_size, r.x + indent, y, .{ 1, 1, 1, 1 }, rest[0..end]);
                rows += 1;
                rest = std.mem.trimStart(u8, rest[end..], " ");
            }
        }
        return rows;
    }

    /// The Battles screen: per battle the selected player fought in, its
    /// title, the fleets, and both sides' ships.
    fn drawBattles(self: *AdLog, u: *const ui.Ui, win: ui.Rect) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const cols = [_]Column{
            .{ .label = "battleName", .rect = "battleTitleHeaderRect" },
            .{ .label = "fleetsInvolved", .rect = "battleFleetsHeaderRect" },
            .{ .label = "alliedShips", .rect = "battleAlliedHeaderRect" },
            .{ .label = "enemyShips", .rect = "battleEnemyHeaderRect" },
        };
        for (cols) |c| {
            const r = self.rect(c.rect) orelse continue;
            self.drawWrapped(u, .{ .x = win.x + r.x, .y = win.y + r.y + 2, .w = r.w, .h = r.h }, self.general_text, self.label(c.label), header_size, header_size + 4);
        }
        const first = self.rect("battle1Data") orelse ui.Rect{ .x = 11, .y = 75, .w = 110, .h = 20 };
        const bottom = win.y + self.number("bottomY", 500);
        const team = self.selectedTeam();
        var y = win.y + first.y;
        var skipped: usize = 0;
        for (0..self.report.log.battles.items.len) |i| {
            const t = self.battleText(a, @intCast(i), team) orelse continue;
            if (skipped < self.scroll[4]) {
                skipped += 1;
                continue;
            }
            if (y >= bottom) break;
            const cells = [_][]const u8{ t.title, t.fleets, t.allies, t.enemies };
            var rows: usize = 3;
            for (cols, cells) |c, cell| {
                const r = self.rect(c.rect) orelse continue;
                rows = @max(rows, self.cellLines(u, .{ .x = win.x + r.x + 6, .y = y, .w = r.w - 6, .h = 0 }, y, bottom, cell, true));
            }
            y += @as(f32, @floatFromInt(rows + 1)) * economy_line;
        }
        self.scrollButtons(u, win, "battles");
    }

    /// The Timeline screen (TimelineScreenInfo::DoPaint): each moment's
    /// share of every player's strength, stacked in the players' colours
    /// across timeLineArea, with the battle and colonisation icons where
    /// they happened, and the legend above.
    fn drawTimeline(self: *AdLog, u: *const ui.Ui, win: ui.Rect) void {
        const yellow: [4]f32 = .{ 1, 0.8, 0, 1 };
        if (self.rect("timeLineTextArea")) |r| self.hud.text(u, header_size, win.x + r.x, win.y + r.y, yellow, self.text("ADLOG_TIMELINE_LABEL"));
        if (self.rect("timeLineBattlesIconArea")) |r| if (self.picture("timelineBattlesIcon")) |t| u.draw(t, within(win, r), .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        if (self.rect("timeLineBattlesArea")) |r| self.hud.text(u, header_size, win.x + r.x, win.y + r.y, yellow, self.text("ADLOG_TIMELINE_BATTLE_ICON"));
        if (self.rect("timeLinePlanetIconArea")) |r| if (self.picture("timelinePlanetIcon")) |t| u.draw(t, within(win, r), .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        if (self.rect("timeLinePlanetArea")) |r| self.drawWrappedLeft(u, within(win, r), yellow, self.text("ADLOG_TIMELINE_PLANET_ICON"), header_size, header_size + 4);
        const area = within(win, self.rect("timeLineArea") orelse ui.Rect{ .x = 10, .y = 64, .w = 610, .h = 440 });
        const snaps = self.report.log.snapshots.items;
        if (snaps.len == 0) return;
        const players = self.report.players;
        const n: f32 = @floatFromInt(snaps.len);
        const cols: usize = @intFromFloat(area.w);
        var x: usize = 0;
        while (x < cols) {
            const i: usize = @min(@as(usize, @intFromFloat(@as(f32, @floatFromInt(x)) * n / area.w)), snaps.len - 1);
            // Columns showing the same snapshot are drawn as one.
            var end = x + 1;
            while (end < cols and @min(@as(usize, @intFromFloat(@as(f32, @floatFromInt(end)) * n / area.w)), snaps.len - 1) == i) end += 1;
            var total: f32 = 0;
            for (players) |p| total += @floatFromInt(snaps[i].strength[@intCast(p.team)]);
            if (total > 0) {
                var y = area.y;
                for (players) |p| {
                    const h = @as(f32, @floatFromInt(snaps[i].strength[@intCast(p.team)])) / total * area.h;
                    if (h > 0) u.draw(&self.hud.white, .{ .x = area.x + @as(f32, @floatFromInt(x)), .y = y, .w = @floatFromInt(end - x), .h = h }, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .{ p.colour[0], p.colour[1], p.colour[2], 1 });
                    y += h;
                }
            }
            x = end;
        }
        // Icons (DebriefingData::WasInBattle / WasPlanetColonized): at the
        // first snapshot whose stardate falls in the battle (or is past the
        // colonisation), in the band of each player involved. With a
        // stardate that never moves (advanceStardate) that is the first
        // snapshot, so the original draws every icon at the left edge.
        const log = &self.report.log;
        for (log.battles.items, 0..) |b, bi| {
            const at = for (snaps, 0..) |s, i| {
                if (self.duringBattle(b, s.tick)) break i;
            } else continue;
            for (players) |p| {
                var in = false;
                for (log.battle_ships.items) |s| {
                    if (s.battle == bi and log.records.items[s.record].team == p.team) in = true;
                }
                if (in) self.timelineIcon(u, area, "timelineBattlesIcon", at, p.team, snaps);
            }
        }
        for (log.colonies.items) |c| {
            const sd = self.stardateAt(c.tick);
            const at = for (snaps, 0..) |s, i| {
                if (self.stardateAt(s.tick) >= sd) break i;
            } else snaps.len - 1;
            self.timelineIcon(u, area, "timelinePlanetIcon", at, c.team, snaps);
        }
    }

    /// An icon with its left edge at snapshot `i`'s column, centred in
    /// `team`'s band there.
    fn timelineIcon(self: *AdLog, u: *const ui.Ui, area: ui.Rect, key: []const u8, i: usize, team: i32, snaps: []const debrief.Snapshot) void {
        const t = self.picture(key) orelse return;
        var total: f32 = 0;
        var above: f32 = 0;
        var mine: f32 = 0;
        for (self.report.players) |p| {
            const v: f32 = @floatFromInt(snaps[i].strength[@intCast(p.team)]);
            if (p.team == team) {
                above = total;
                mine = v;
            }
            total += v;
        }
        if (total <= 0) return;
        const size: f32 = 26;
        const cy = area.y + (above + mine / 2) / total * area.h;
        const x = area.x + @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(snaps.len)) * area.w;
        u.draw(t, .{ .x = @min(x, area.x + area.w - size), .y = cy - size / 2, .w = size, .h = size }, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
    }

    /// Word-wrapped lines from the left of `r`.
    fn drawWrappedLeft(self: *AdLog, u: *const ui.Ui, r: ui.Rect, colour: [4]f32, cell: []const u8, size: f32, step: f32) void {
        var y = r.y;
        var rest = std.mem.trim(u8, cell, " ");
        while (rest.len > 0) {
            var end: usize = 0;
            var i: usize = 0;
            while (i <= rest.len) : (i += 1) {
                if (i == rest.len or rest[i] == ' ') {
                    if (end > 0 and self.hud.textWidth(size, rest[0..i]) > r.w) break;
                    end = i;
                }
            }
            self.hud.text(u, size, r.x, y, colour, rest[0..end]);
            y += step;
            rest = std.mem.trimStart(u8, rest[end..], " ");
        }
    }

    /// Save to text (the screens' SaveToFile): Score, Military, Economy,
    /// Battles, Ships, Build and Tally, each as "\t\t-Title-", then per
    /// player "----- Name\t(Relation)\tRace -----" and its lines, tab
    /// separated, with CRLF line ends. Written to AdmiralsLog_<name>_(yyyy_
    /// mm_dd)_(hh_mm).txt in opensa2's AdmiralsLog folder (the game writes
    /// to its install).
    /// - The Battles title is the key ADLOG_BATTLE_TAB, which the string
    ///   table lacks, so the original prints the key itself.
    /// - Build lists, before the player's own unit types, the enemy types
    ///   it destroyed, none built ("+-54522.2").
    /// - Tally lists the classes alphabetically for the player shown (the
    ///   screen sorts that list in place) and in class order for the rest.
    fn saveText(self: *AdLog) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var out: std.ArrayList(u8) = .empty;
        const S = struct {
            fn crlf(o: *std.ArrayList(u8), al: Allocator, s: []const u8) void {
                for (s) |c| {
                    if (c == '\n') o.append(al, '\r') catch return;
                    o.append(al, c) catch return;
                }
            }
        };
        const rule = "--------------------------------\r\n\r\n";
        const tables = [_]struct { title: []const u8, tab: u8, columns: []const Column }{
            .{ .title = "ADLOG_SCORE_TAB", .tab = 0, .columns = &score_columns },
            .{ .title = "ADLOG_MILITARY_TAB", .tab = 1, .columns = &military_columns },
            .{ .title = "ADLOG_ECONOMY_TAB", .tab = 2, .columns = &economy_columns },
        };
        for (tables) |sc| {
            out.print(a, "\t\t-{s}-\r\n\r\n", .{self.text(sc.title)}) catch return;
            for (self.report.players, 0..) |p, i| {
                self.playerHeader(a, &out, p);
                for (sc.columns, 0..) |c, k| {
                    var buf: [512]u8 = undefined;
                    out.print(a, "{s}\t{s}\r\n", .{ self.label(c.label), self.cellText(&buf, sc.tab, k, i, '\t') }) catch return;
                }
                out.appendSlice(a, "\r\n") catch return;
            }
            out.appendSlice(a, rule) catch return;
        }
        out.print(a, "\t\t-{s}-\r\n\r\n", .{self.text("ADLOG_BATTLE_TAB")}) catch return;
        for (self.report.players) |p| {
            self.playerHeader(a, &out, p);
            for (0..self.report.log.battles.items.len) |bi| {
                const bt = self.battleText(a, @intCast(bi), p.team) orelse continue;
                S.crlf(&out, a, std.fmt.allocPrint(a, "{s}\t{s}\t{s}\t{s}\t\n", .{ bt.title, bt.fleets, bt.allies, bt.enemies }) catch return);
            }
            out.appendSlice(a, "\r\n") catch return;
        }
        out.appendSlice(a, rule) catch return;
        out.print(a, "\t\t-{s}-\r\n\r\n", .{self.text("ADLOG_SHIPS_TAB")}) catch return;
        for (self.report.players) |p| {
            self.playerHeader(a, &out, p);
            for (self.shipRecords(a, p.team, 0)) |index| {
                for (self.shipLines(a, index)) |line| out.print(a, "{s}\r\n", .{line}) catch return;
            }
            out.appendSlice(a, "\r\n") catch return;
        }
        out.appendSlice(a, rule) catch return;
        out.print(a, "\t\t-{s}-\r\n\r\n", .{self.text("ADLOG_BUILD_TAB")}) catch return;
        for (self.report.players) |p| {
            self.playerHeader(a, &out, p);
            for (self.buildRows(a, p.team, true)) |row| {
                out.print(a, "{s}\t{s}\r\n\t{s}\t{s}\r\n\t{s}\t{d}\r\n\t{s}\t{d}\r\n\t\r\n", .{
                    self.label(build_columns[0].label), row.unit,
                    self.label(build_columns[1].label), self.buildFirst(a, row),
                    self.label(build_columns[2].label), row.built,
                    self.label(build_columns[3].label), row.lost,
                }) catch return;
            }
            out.appendSlice(a, "\r\n") catch return;
        }
        out.appendSlice(a, rule) catch return;
        out.print(a, "\t\t-{s}-\r\n\r\n", .{self.text("ADLOG_TALLY_TAB")}) catch return;
        for (self.report.players, 0..) |p, pi| {
            self.playerHeader(a, &out, p);
            const ti: usize = if (p.team >= 0 and p.team < debrief.max_teams) @intCast(p.team) else continue;
            const order = if (pi == self.player) &alphabetical_classes else &class_order;
            for (order) |cls| {
                const t = self.report.log.tally[ti][cls];
                out.print(a, "{s}\t{s}\r\n\t{s}\t{d}\r\n\t{s}\t{d}\r\n\t{s}\t{d}\r\n\t{s}\t{d}\r\n\t\r\n", .{
                    self.label(tally_columns[0].label), className(a, cls),
                    self.label(tally_columns[1].label), t.built,
                    self.label(tally_columns[2].label), t.lost,
                    self.label(tally_columns[3].label), t.kills,
                    self.label(tally_columns[4].label), t.destroyed,
                }) catch return;
            }
            out.appendSlice(a, "\r\n") catch return;
        }
        out.appendSlice(a, rule) catch return;
        const user = self.user orelse {
            self.save_message = self.text("ADLOG_SAVE_FAILURE");
            return;
        };
        const dir = user.dir orelse {
            self.save_message = self.text("ADLOG_SAVE_FAILURE");
            return;
        };
        const now = std.Io.Clock.real.now(self.io);
        const secs: u64 = @intCast(@max(@divFloor(now.nanoseconds, std.time.ns_per_s), 0));
        const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
        const day = es.getEpochDay().calculateYearDay();
        const md = day.calculateMonthDay();
        const ds = es.getDaySeconds();
        const name = if (self.report.players.len > 0) self.report.players[0].name else "Player";
        const file = std.fmt.allocPrint(a, "AdmiralsLog/AdmiralsLog_{s}_({d:0>4}_{d:0>2}_{d:0>2})_({d:0>2}_{d:0>2}).txt", .{ name, day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour() }) catch return;
        dir.createDirPath(self.io, "AdmiralsLog") catch {};
        dir.writeFile(self.io, .{ .sub_path = file, .data = out.items }) catch |err| {
            std.debug.print("opensa2: cannot save the Admiral's Log ({t})\n", .{err});
            self.save_message = self.text("ADLOG_SAVE_FAILURE");
            return;
        };
        std.debug.print("opensa2: Admiral's Log saved to {s}/{s}\n", .{ user.path, file });
        self.save_message = "Saved to the AdmiralsLog folder in opensa2's settings folder.";
    }

    /// "----- Player\t(Ally)\tFederation -----".
    fn playerHeader(self: *const AdLog, a: Allocator, out: *std.ArrayList(u8), p: play_mod.ReportPlayer) void {
        out.print(a, "----- {s}\t({s})\t{s} -----\r\n", .{ if (p.name.len > 0) p.name else self.text("Unallied"), self.relationText(p), raceName(p.race) }) catch {};
    }

    fn drawMenuButton(self: *AdLog, u: *const ui.Ui, rect_key: []const u8, normal: []const u8, down: []const u8, id: Button, text_key: []const u8) void {
        const r = self.rect(rect_key) orelse return;
        const pressed = if (self.pressed) |p| std.meta.eql(p, id) else false;
        if (self.picture(if (pressed) down else normal)) |t| u.draw(t, r, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        self.hud.textCentered(u, button_size, r, self.button_text, self.text(text_key));
    }

    fn drawPlayer(self: *AdLog, u: *const ui.Ui, p: play_mod.ReportPlayer, i: usize) void {
        const r = self.playerRect(i) orelse return;
        if (self.picture(if (self.player == i) "playerButtonH" else "playerButton")) |t| u.draw(t, r, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        // The name (at most 15 characters), then the relation and WINNER.
        const name = if (p.name.len > 0) p.name[0..@min(p.name.len, 15)] else self.text("Unallied");
        self.hud.text(u, button_size, r.x + 8, r.y + 5, self.button_text, name);
        var buf: [96]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.writeAll(self.relationText(p)) catch {};
        if (self.report.log.winner[@intCast(p.team)]) w.print("   {s}", .{self.text("ADLOG_WINNER_LABEL")}) catch {};
        self.hud.text(u, button_size, r.x + 8, r.y + 5 + button_size + 2, self.button_text, w.buffered());
        var key_buf: [48]u8 = undefined;
        const icon_key = std.fmt.bufPrint(&key_buf, "{s}RaceIcon", .{p.race}) catch return;
        if (self.picture(icon_key)) |t| u.draw(t, .{ .x = r.x + 95, .y = r.y + 11, .w = 26, .h = 26 }, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ p.colour[0], p.colour[1], p.colour[2], 1 });
    }

    /// A screen's headers and a row of cells per player.
    fn drawTable(self: *AdLog, u: *const ui.Ui, win: ui.Rect, columns: []const Column) void {
        const first = self.rect(columns[0].rect) orelse return;
        const space = self.number("betweenPlayerSpace", 7);
        for (columns) |c| {
            const r = self.rect(c.rect) orelse continue;
            // 0x115: centred, word-wrapped, from the top (DT_VCENTER needs
            // DT_SINGLELINE).
            self.drawWrapped(u, .{ .x = win.x + r.x, .y = win.y + r.y + 2, .w = r.w, .h = r.h }, self.general_text, self.label(c.label), header_size, header_size + 4);
        }
        var y = win.y + first.y + first.h + space;
        for (self.report.players, 0..) |p, i| {
            const colour: [4]f32 = .{ p.colour[0], p.colour[1], p.colour[2], 1 };
            for (columns, 0..) |c, k| {
                const r = self.rect(c.rect) orelse continue;
                var buf: [512]u8 = undefined;
                const cell = self.cellText(&buf, self.tab, k, i, ' ');
                self.drawCell(u, .{ .x = win.x + r.x, .y = y, .w = r.w, .h = row_h }, colour, cell, self.tab == 0);
            }
            y += row_h + space;
        }
    }

    /// The text word-wrapped to the cell and each line centred, from the
    /// top (DT_CENTER | DT_WORDBREAK; the original's "Killed: 0 Lost: 0"
    /// runs on until the width is used), or one line centred both ways on
    /// the Score screen (0x125: DT_VCENTER | DT_SINGLELINE).
    fn drawCell(self: *AdLog, u: *const ui.Ui, r: ui.Rect, colour: [4]f32, cell: []const u8, single_line: bool) void {
        if (single_line) {
            self.hud.textCentered(u, cell_size, r, colour, cell);
            return;
        }
        const economy = self.tab == 2;
        self.drawWrapped(u, r, colour, cell, if (economy) economy_size else cell_size, if (economy) economy_line else cell_line);
    }

    /// Word-wrapped, centred lines from the top of `r`.
    fn drawWrapped(self: *AdLog, u: *const ui.Ui, r: ui.Rect, colour: [4]f32, cell: []const u8, size: f32, step: f32) void {
        var y = r.y + 2;
        var rest = std.mem.trim(u8, cell, " ");
        while (rest.len > 0) {
            // As many words as fit (at least one).
            var end: usize = 0;
            var i: usize = 0;
            while (i <= rest.len) : (i += 1) {
                if (i == rest.len or rest[i] == ' ') {
                    if (end > 0 and self.hud.textWidth(size, rest[0..i]) > r.w - 4) break;
                    end = i;
                }
            }
            const line = rest[0..end];
            const lw = self.hud.textWidth(size, line);
            self.hud.text(u, size, r.x + (r.w - lw) / 2, y, colour, line);
            y += step;
            rest = std.mem.trimStart(u8, rest[end..], " ");
        }
    }
};

/// Parts of a cell joined by a separator.
const Parts = struct {
    w: *std.Io.Writer,
    sep: u8,
    first: bool = true,

    fn add(p: *Parts, comptime format: []const u8, args: anytype) void {
        if (!p.first) p.w.writeByte(p.sep) catch {};
        p.first = false;
        p.w.print(format, args) catch {};
    }
};

/// DebriefingData::GetRaceDisplayName.
fn raceName(race: []const u8) []const u8 {
    const names = [_][2][]const u8{
        .{ "federation", "Federation" },
        .{ "klingon", "Klingon" },
        .{ "romulan", "Romulan" },
        .{ "borg", "Borg" },
        .{ "cardassian", "Cardassian" },
        .{ "species8472", "Species 8472" },
    };
    for (names) |n| if (std.ascii.eqlIgnoreCase(n[0], race)) return n[1];
    return race;
}

/// The Tally's classes in class order, and alphabetically (the screen).
const class_order = blk: {
    var o: [debrief.class_count]u8 = undefined;
    for (&o, 0..) |*x, i| x.* = i;
    break :blk o;
};
const alphabetical_classes = blk: {
    var o = class_order;
    for (0..o.len) |i| {
        for (i + 1..o.len) |j| {
            if (std.mem.lessThan(u8, debrief.class_names[o[j]], debrief.class_names[o[i]])) {
                const t = o[i];
                o[i] = o[j];
                o[j] = t;
            }
        }
    }
    break :blk o;
};

/// "Assault": a class name with a capital.
fn className(a: Allocator, cls: u8) []const u8 {
    const raw = debrief.class_names[cls];
    const out = a.dupe(u8, raw) catch return raw;
    out[0] = std.ascii.toUpper(out[0]);
    return out;
}

/// g_current_stardate after `cycles` game cycles from `start`
/// (Program::GameProcess): each cycle adds `step` (cfgSTARDATE_PER_SECOND
/// x the cycle's seconds) to an f32 (StarDate::operator+=). Each sum
/// rounds to the f32 spacing there, so near 54522 (spacing 1/256) a 0.1 s
/// cycle's 0.0014 rounds away and the stardate never moves, as the
/// original's logs show (one stardate throughout).
pub fn advanceStardate(start: f32, step: f32, cycles: u64) f32 {
    var sd = start;
    var n = cycles;
    while (n > 0) {
        const next = sd + step;
        if (next == sd) break;
        if (!(sd > 0) or !std.math.isFinite(next)) {
            sd = next;
            n -= 1;
            continue;
        }
        // Every cycle adds the same rounded amount until the next power of
        // two, where the spacing changes: take those cycles at once.
        const inc: f64 = next - sd;
        const f: f64 = sd;
        const limit = std.math.exp2(@floor(std.math.log2(f)) + 1);
        const room = @floor((limit - f) / inc);
        if (room < 2) {
            sd = next;
            n -= 1;
            continue;
        }
        const k: u64 = @min(@as(u64, @intFromFloat(@min(room - 1, 1e18))), n);
        sd = @floatCast(f + @as(f64, @floatFromInt(k)) * inc);
        n -= k;
    }
    return sd;
}

test "the stardate stays where an f32 cannot add a cycle's step" {
    try std.testing.expectEqual(@as(f32, 54522.2), advanceStardate(54522.2, 0.1 * 0.01389, 36000));
    // Lower down it moves, as cycle by cycle.
    var sd: f32 = 100;
    for (0..5000) |_| sd += @as(f32, 0.1 * 0.01389);
    try std.testing.expectEqual(sd, advanceStardate(100, 0.1 * 0.01389, 5000));
}

/// `format` with its first `marker` replaced by `value`.
fn replaceFirst(a: Allocator, format: []const u8, marker: []const u8, value: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, format, marker) orelse return format;
    return std.mem.concat(a, u8, &.{ format[0..at], value, format[at + marker.len ..] }) catch format;
}

/// `format` with its "%s" replaced by `value`.
fn fill(a: Allocator, format: []const u8, value: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, format, "%s") orelse return format;
    return std.mem.concat(a, u8, &.{ format[0..at], value, format[at + 2 ..] }) catch format;
}

fn readAnyCase(io: Io, dir: Io.Dir, name: []const u8, a: Allocator) ![]u8 {
    const limit: Io.Limit = .limited(1 << 20);
    if (dir.readFileAlloc(io, name, a, limit)) |bytes| return bytes else |_| {}
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .file and std.ascii.eqlIgnoreCase(entry.name, name))
            return dir.readFileAlloc(io, entry.name, a, limit);
    }
    return error.FileNotFound;
}

test "cfg keys" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("cfgShipsKilled", Weights.cfgKey(&buf, "ships_killed"));
    try std.testing.expectEqualStrings("cfgWINNERS_BONUS", Weights.cfgKey(&buf, "winners_bonus"));
}
