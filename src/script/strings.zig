//! The game's localized string table (Dynamic_Localized_Strings.h in the
//! install): C source with `"KEY", "text",` pairs inside an array
//! initialiser. Mission scripts show texts by key (`ShowTitle(..,
//! "MISSION_..._TITLE")`).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Table = struct {
    map: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// The text for `key`, or the key itself.
    pub fn get(self: *const Table, key: []const u8) []const u8 {
        return self.map.get(key) orelse key;
    }
};

/// Reads every `"key", "text"` pair (string literals separated by a comma,
/// `//` comments skipped). Escapes `\n` and `\"` are decoded.
pub fn parse(arena: Allocator, src: []const u8) Allocator.Error!Table {
    var t: Table = .{};
    var pending: ?[]const u8 = null;
    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i = if (std.mem.indexOfPos(u8, src, i + 2, "*/")) |e| e + 2 else src.len;
            continue;
        }
        if (c == '"') {
            var out: std.ArrayList(u8) = .empty;
            i += 1;
            while (i < src.len and src[i] != '"') : (i += 1) {
                if (src[i] == '\\' and i + 1 < src.len) {
                    i += 1;
                    try out.append(arena, switch (src[i]) {
                        'n' => '\n',
                        't' => '\t',
                        else => src[i],
                    });
                } else try out.append(arena, src[i]);
            }
            i += 1;
            const s = out.items;
            if (pending) |key| {
                try t.map.put(arena, key, s);
                pending = null;
            } else pending = s;
            continue;
        }
        // Anything but whitespace and the separating comma breaks a pair.
        if (c != ',' and !std.ascii.isWhitespace(c)) pending = null;
        i += 1;
    }
    return t;
}

test parse {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src =
        \\// header "not a pair"
        \\struct X { char a[5]; };
        \\X table[] = {
        \\    "KEY_ONE",      "First text",
        \\    "KEY_TWO",  /* c */ "Line\nbreak \"quoted\"",
        \\};
        \\#define LAST "x"
    ;
    const t = try parse(arena.allocator(), src);
    try std.testing.expectEqualStrings("First text", t.get("KEY_ONE"));
    try std.testing.expectEqualStrings("Line\nbreak \"quoted\"", t.get("KEY_TWO"));
    try std.testing.expectEqualStrings("MISSING", t.get("MISSING"));
}
