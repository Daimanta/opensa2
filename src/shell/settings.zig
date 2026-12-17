//! The player's settings as the options screens change them, kept in our
//! own small text file (one `key value` per line) so the original game's
//! profile is never touched. Defaults and ranges follow the game's
//! GameConfiguration and its options screens; numbers are slider
//! positions (see `range`):
//! - sound: volumes 0..20 (20), 16 sound channels (cycled 4, 8 .. 32),
//!   unit speech and hardware acceleration on;
//! - game: speed 1..6, mouse scroll 1..50 (10 x speed), keyboard scroll
//!   0..20 (speed - 1), mouse hold 0..10 ((level - 0.15) / 0.1), AI cost
//!   and build-time handicaps 0..20 (handicap / 0.1), difficulty
//!   0 easy .. 3 hardcore, interface mode (left or right click);
//! - graphics: gamma 0..10, selection opacity 0..6, detail 0..4, and the
//!   hardware vertex processing, bump mapping, cinematic window and
//!   asynchronous cursor switches.

const std = @import("std");

pub const max_volume = 20;

pub const Settings = struct {
    music_volume: u8 = max_volume,
    voice_volume: u8 = max_volume,
    effects_volume: u8 = max_volume,
    button_volume: u8 = max_volume,
    sound_channels: u8 = 16,
    unit_speech: bool = true,
    hardware_sound: bool = true,
    game_speed: u8 = 3,
    mouse_scroll: u8 = 10,
    /// KEYBOARD_SCROLL_RATE (2) - 1.
    keyboard_scroll: u8 = 1,
    mouse_hold: u8 = 1,
    ai_cost_handicap: u8 = 10,
    ai_build_handicap: u8 = 10,
    difficulty: u8 = 1,
    left_click: bool = false,
    gamma: u8 = 5,
    /// The profile's 0.625 (GameConfiguration ctor) x 16 - 4.
    selection_opacity: u8 = 6,
    detail: u8 = 4,
    hardware_vertex: bool = true,
    bump_mapping: bool = true,
    cinematic_window: bool = true,
    async_cursor: bool = true,

    const names = .{
        "music_volume",      "voice_volume",    "effects_volume",  "button_volume",
        "sound_channels",    "unit_speech",     "hardware_sound",  "game_speed",
        "mouse_scroll",      "keyboard_scroll", "mouse_hold",      "ai_cost_handicap",
        "ai_build_handicap", "difficulty",      "left_click",      "gamma",
        "selection_opacity", "detail",          "hardware_vertex", "bump_mapping",
        "cinematic_window",  "async_cursor",
    };

    /// The slider range (min, max) of a number setting.
    pub fn range(comptime name: []const u8) [2]u8 {
        const table = .{
            .{ "music_volume", 0, max_volume },   .{ "voice_volume", 0, max_volume },
            .{ "effects_volume", 0, max_volume }, .{ "button_volume", 0, max_volume },
            .{ "sound_channels", 4, 32 },         .{ "game_speed", 1, 6 },
            .{ "mouse_scroll", 1, 50 },           .{ "keyboard_scroll", 0, 20 },
            .{ "mouse_hold", 0, 10 },             .{ "ai_cost_handicap", 0, 20 },
            .{ "ai_build_handicap", 0, 20 },      .{ "difficulty", 0, 3 },
            .{ "gamma", 0, 10 },                  .{ "selection_opacity", 0, 6 },
            .{ "detail", 0, 4 },
        };
        inline for (table) |t| if (comptime std.mem.eql(u8, t[0], name)) return .{ t[1], t[2] };
        @compileError("no range for " ++ name);
    }

    /// Written as `version` so later fixes to the defaults can tell files
    /// that still hold the old ones.
    pub const version = 2;

    /// Reads `key value` lines; unknown keys and bad values are skipped.
    pub fn parse(src: []const u8) Settings {
        var s: Settings = .{};
        var file_version: u32 = 1;
        var lines = std.mem.splitScalar(u8, src, '\n');
        while (lines.next()) |raw| {
            var it = std.mem.tokenizeAny(u8, raw, " \t\r=");
            const key = it.next() orelse continue;
            const value = it.next() orelse continue;
            if (std.mem.eql(u8, key, "version")) file_version = std.fmt.parseInt(u32, value, 10) catch 1;
            inline for (names) |name| {
                if (std.mem.eql(u8, key, name)) {
                    switch (@FieldType(Settings, name)) {
                        u8 => if (std.fmt.parseInt(u8, value, 10)) |v| {
                            @field(s, name) = v;
                        } else |_| {},
                        bool => @field(s, name) = std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true"),
                        else => {},
                    }
                }
            }
        }
        // Files from before version 2 saved our earlier, wrong defaults
        // for these two; untouched, they become the game's.
        if (file_version < 2) {
            if (s.keyboard_scroll == 0) s.keyboard_scroll = 1;
            if (s.selection_opacity == 3) s.selection_opacity = 6;
        }
        s.clamp();
        return s;
    }

    fn clamp(s: *Settings) void {
        inline for (names) |n| {
            if (@FieldType(Settings, n) == u8) {
                const r = range(n);
                @field(s, n) = std.math.clamp(@field(s, n), r[0], r[1]);
            }
        }
        s.sound_channels = s.sound_channels / 4 * 4;
    }

    /// Writes the settings in the form `parse` reads.
    pub fn format(s: Settings, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("version {d}\n", .{version});
        inline for (names) |name| {
            switch (@FieldType(Settings, name)) {
                u8 => try w.print("{s} {d}\n", .{ name, @field(s, name) }),
                bool => try w.print("{s} {d}\n", .{ name, @intFromBool(@field(s, name)) }),
                else => {},
            }
        }
    }

    /// The next sound channel count after `n`: 4 more, back to 4 past 32.
    pub fn nextChannels(n: u8) u8 {
        return if (n + 4 > 32) 4 else n + 4;
    }

    /// A volume as a gain, 0..1.
    pub fn gain(volume: u8) f32 {
        return @as(f32, @floatFromInt(volume)) / max_volume;
    }

    /// How fast game time runs (getGameSpeedModifier): speed / 3, so the
    /// default 3 is real time. Cutscenes always run at 1.
    pub fn speedFactor(s: Settings) f32 {
        return @as(f32, @floatFromInt(s.game_speed)) / 3;
    }

    /// The profile's mouse scroll rate (+0x08): slider / 10.
    pub fn mouseScrollRate(s: Settings) f32 {
        return @as(f32, @floatFromInt(s.mouse_scroll)) / 10;
    }

    /// The profile's keyboard scroll rate (+0x0c): slider + 1.
    pub fn keyboardScrollRate(s: Settings) f32 {
        return @as(f32, @floatFromInt(s.keyboard_scroll)) + 1;
    }

    /// The profile's mouse hold level in seconds (+0x18): 0.15 + slider x
    /// 0.1 (GameSettingsDlgProc).
    pub fn mouseHoldLevel(s: Settings) f32 {
        return 0.15 + @as(f32, @floatFromInt(s.mouse_hold)) * 0.1;
    }

    /// The profile's selection opacity (+0x48): (slider + 4) / 16.
    pub fn selectionOpacity(s: Settings) f32 {
        return (@as(f32, @floatFromInt(s.selection_opacity)) + 4) / 16;
    }
};

test "files without a version get the corrected defaults" {
    const old = Settings.parse("keyboard_scroll 0\nselection_opacity 3\n");
    try std.testing.expectEqual(1, old.keyboard_scroll);
    try std.testing.expectEqual(6, old.selection_opacity);
    const new = Settings.parse("version 2\nkeyboard_scroll 0\nselection_opacity 3\n");
    try std.testing.expectEqual(0, new.keyboard_scroll);
    try std.testing.expectEqual(3, new.selection_opacity);
    try std.testing.expectEqual(1, new.speedFactor());
    try std.testing.expectEqual(0.625, Settings.parse("").selectionOpacity());
}

test Settings {
    const s = Settings.parse("music_volume 7\r\nunit_speech 0\nsound_channels 40\nbogus 3\neffects_volume x\n");
    try std.testing.expectEqual(7, s.music_volume);
    try std.testing.expectEqual(false, s.unit_speech);
    try std.testing.expectEqual(32, s.sound_channels);
    try std.testing.expectEqual(max_volume, s.effects_volume);
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.format(&w);
    const again = Settings.parse(w.buffered());
    try std.testing.expectEqual(s, again);
    try std.testing.expectEqual(4, Settings.nextChannels(32));
    try std.testing.expectEqual(20, Settings.nextChannels(16));
    const t = Settings.parse("game_speed 9\ndifficulty 2\nleft_click 1\n");
    try std.testing.expectEqual(6, t.game_speed);
    try std.testing.expectEqual(2, t.difficulty);
    try std.testing.expectEqual(true, t.left_click);
    try std.testing.expectEqual([2]u8{ 1, 50 }, Settings.range("mouse_scroll"));
}
