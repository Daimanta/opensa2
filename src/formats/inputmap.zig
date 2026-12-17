//! Input.map: the game's key and mouse bindings (the input system's
//! action table). Each action is a name and a block of lines
//! `+ device key` (must be held) or `- device key` (must not be); `#`
//! starts a comment.
//!
//!     attack {
//!         + keyboard  A
//!         - keyboard  Control
//!     }
//!
//! Only keyboard lines are kept here; mouse actions come out empty.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Binding = struct {
    action: []const u8,
    /// Key names that must be down ("A", "F1", "Control", "GreyHome").
    held: []const []const u8,
    /// Key names that must not be.
    not_held: []const []const u8,
};

/// Parses `text`; the names point into it.
pub fn parse(arena: Allocator, text: []const u8) ![]Binding {
    var out: std.ArrayList(Binding) = .empty;
    var held: std.ArrayList([]const u8) = .empty;
    var not_held: std.ArrayList([]const u8) = .empty;
    var action: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, if (std.mem.indexOfScalar(u8, raw, '#')) |c| raw[0..c] else raw, " \t\r");
        if (line.len == 0) continue;
        if (action == null) {
            // "name {" (the brace may stand on the next line).
            const name = std.mem.trim(u8, std.mem.trimEnd(u8, line, "{"), " \t");
            if (name.len > 0 and std.mem.indexOfAny(u8, name, " \t") == null) {
                action = name;
                held.clearRetainingCapacity();
                not_held.clearRetainingCapacity();
            }
            continue;
        }
        if (line[0] == '{') continue;
        if (line[0] == '}') {
            try out.append(arena, .{ .action = action.?, .held = try arena.dupe([]const u8, held.items), .not_held = try arena.dupe([]const u8, not_held.items) });
            action = null;
            continue;
        }
        if (line[0] != '+' and line[0] != '-') continue;
        var it = std.mem.tokenizeAny(u8, line[1..], " \t");
        const device = it.next() orelse continue;
        const key = it.next() orelse continue;
        if (!std.ascii.eqlIgnoreCase(device, "keyboard")) continue;
        try (if (line[0] == '+') &held else &not_held).append(arena, key);
    }
    return out.items;
}

test "Input.map bindings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const text = "# comment\nleft_click {\n\t+ mouse\tLeftBtn\n}\nattack {\n\t+ keyboard\tA\t# the key\n\t- keyboard\tControl\n}\nselect_all\n{\n\t+ keyboard A\n\t+ keyboard Control\n}\n";
    const b = try parse(arena_state.allocator(), text);
    try std.testing.expectEqual(@as(usize, 3), b.len);
    try std.testing.expectEqualStrings("left_click", b[0].action);
    try std.testing.expectEqual(@as(usize, 0), b[0].held.len);
    try std.testing.expectEqualStrings("attack", b[1].action);
    try std.testing.expectEqualStrings("A", b[1].held[0]);
    try std.testing.expectEqualStrings("Control", b[1].not_held[0]);
    try std.testing.expectEqualStrings("select_all", b[2].action);
    try std.testing.expectEqual(@as(usize, 2), b[2].held.len);
}
