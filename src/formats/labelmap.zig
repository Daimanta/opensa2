//! label.map in the install: the shell's texts (button labels, titles),
//! looked up by section and key (the game's read_text_label). Sections
//! look like
//!
//!     section_name {
//!         + key   {text}
//!     }
//!
//! Lines outside braces that start with "//" or "#" are comments.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const LabelMap = struct {
    /// "section/key" → text.
    map: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// The text of `key` in `section`, or null.
    pub fn find(self: *const LabelMap, section: []const u8, key: []const u8) ?[]const u8 {
        var buf: [256]u8 = undefined;
        const k = joinKey(&buf, section, key) orelse return null;
        return self.map.get(k);
    }

    /// The text of `key` in `section`, or the key itself.
    pub fn get(self: *const LabelMap, section: []const u8, key: []const u8) []const u8 {
        return self.find(section, key) orelse key;
    }
};

fn joinKey(buf: []u8, section: []const u8, key: []const u8) ?[]const u8 {
    if (section.len + key.len + 1 > buf.len) return null;
    for (section, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    buf[section.len] = '/';
    for (key, 0..) |c, i| buf[section.len + 1 + i] = std.ascii.toLower(c);
    return buf[0 .. section.len + 1 + key.len];
}

pub fn parse(arena: Allocator, src: []const u8) Allocator.Error!LabelMap {
    var out: LabelMap = .{};
    var section: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "//") or line[0] == '#') continue;
        if (section == null) {
            // "name {" opens a section.
            if (std.mem.endsWith(u8, line, "{")) {
                const name = std.mem.trim(u8, line[0 .. line.len - 1], " \t");
                if (name.len > 0) section = name;
            }
            continue;
        }
        if (line[0] == '}') {
            section = null;
            continue;
        }
        if (line[0] != '+') continue;
        // "+ key {text}"
        const open = std.mem.indexOfScalar(u8, line, '{') orelse continue;
        const close = std.mem.lastIndexOfScalar(u8, line, '}') orelse continue;
        if (close < open) continue;
        const key = std.mem.trim(u8, line[1..open], " \t");
        if (key.len == 0) continue;
        var buf: [256]u8 = undefined;
        const k = joinKey(&buf, section.?, key) orelse continue;
        try out.map.put(arena, try arena.dupe(u8, k), line[open + 1 .. close]);
    }
    return out;
}

test parse {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const src = "// a comment\nfirst_menu {\n\t+ title\t\t{FIRST}\n\t+ go_on {Go on}\n}\n\nsecond {\n\t+ title {Second Title}\n}\n";
    const m = try parse(arena.allocator(), src);
    try std.testing.expectEqualStrings("FIRST", m.get("first_menu", "title"));
    try std.testing.expectEqualStrings("Go on", m.get("First_Menu", "go_on"));
    try std.testing.expectEqualStrings("Second Title", m.get("second", "title"));
    try std.testing.expectEqualStrings("missing", m.get("second", "missing"));
    try std.testing.expectEqual(null, m.find("third", "title"));
}
