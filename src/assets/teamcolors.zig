//! Player colours from `odf/other/teamcolor.odf` (`red = 1.0 0.0 0.0`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const odf = @import("../formats/odf.zig");

pub const Colour = struct {
    name: []const u8,
    rgb: [3]f32,
};

/// Colours in file order. Strings point into `db`.
pub fn load(arena: Allocator, db: *const odf.Database) Allocator.Error![]const Colour {
    const file = db.getFile("teamcolor.odf") orelse return &.{};
    var out: std.ArrayList(Colour) = .empty;
    for (file.items) |item| switch (item) {
        .entry => |e| {
            if (e.tokens.len < 3) continue;
            var rgb: [3]f32 = undefined;
            for (&rgb, e.tokens[0..3]) |*c, t| c.* = odf.parseFloat(t.text) orelse 0;
            try out.append(arena, .{ .name = e.key_raw, .rgb = rgb });
        },
        .include => {},
    };
    return out.items;
}

/// TeamColor::s_colorName (0x6fe7c0): the colour keys looked up in
/// teamcolor.odf, in the order maps and saves number them.
pub const colour_names = [_][]const u8{
    "empty",   "white",    "red",     "blue",     "green",       "yellow",       "purple",
    "cyan",    "brown",    "orange",  "pink",     "magenta",     "gray",         "black",
    "ferengi", "dominion", "klingon", "romulan",  "borg",        "federation",   "cardassian",
    "breen",   "sona",     "alien",   "brickred", "burntsienna", "ceruleanblue", "species8472",
};

/// Colour by TeamColor index.
pub fn byIndex(colours: []const Colour, index: i32) ?[3]f32 {
    if (index < 0 or index >= colour_names.len) return null;
    return find(colours, colour_names[@intCast(index)]);
}

pub fn find(colours: []const Colour, name: []const u8) ?[3]f32 {
    for (colours) |c| if (std.ascii.eqlIgnoreCase(c.name, name)) return c.rgb;
    return null;
}

/// Default colour per team number for viewers. The game takes player
/// colours from game setup and from each map's player slots, which name a
/// colour of this table (a2_fed02: "federation" for the player, "gray"
/// for team 2); these are the fallback. Team 0 is neutral.
pub const default_team_order = [_][]const u8{ "empty", "blue", "red", "green", "yellow", "purple", "cyan", "orange", "pink" };

test "load and find" {
    var db = odf.Database.init(std.testing.allocator);
    defer db.deinit();
    try db.add("teamcolor.odf", "other", "red\t=\t1.0\t0.0\t0.0\nblue   =\t0.0\t0.4\t1.0\n");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const c = try load(arena.allocator(), &db);
    try std.testing.expectEqual(@as(usize, 2), c.len);
    try std.testing.expectEqual([3]f32{ 0, 0.4, 1 }, find(c, "BLUE").?);
}
