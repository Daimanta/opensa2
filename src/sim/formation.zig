//! Formations: slot offsets for group moves.
//!
//! The game reads formations from `AI/formations/*.frm`: C-like files with a
//! `formationSpec` table whose rows are `rank, x, y, z, 'P0', ... 'P6'` —
//! the order ships take the slots in, the slot's offset in units of the
//! formation spacing (RTS_CFG.h FORMATION_SPACING = 100; x right, y up,
//! z forward), and the ship classes that prefer it. It also has built-in
//! X, cross and sheet formations whose slot tables are in its code; the
//! ones here are made up in the same spirit.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// RTS_CFG.h FORMATION_SPACING.
pub const spacing: f32 = 100;

pub const Slot = struct {
    rank: i32,
    /// In units of `spacing`: x right, y up, z forward.
    offset: [3]f32,
    /// Ship classes (`shipType` letters) wanted here, best first; '?' takes
    /// any ship. All '?' when the table gives none.
    prefs: [7]u8 = @splat('?'),
};

pub const Formation = struct {
    name: []const u8,
    /// Sorted by rank.
    slots: []const Slot,
};

/// Reads the slot table of a `.frm` file: every line that starts with an
/// integer followed by three numbers.
pub fn parse(arena: Allocator, name: []const u8, src: []const u8) Allocator.Error!Formation {
    var slots: std.ArrayList(Slot) = .empty;
    var lines = std.mem.splitAny(u8, src, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0 or line[0] == '/') continue;
        var it = std.mem.tokenizeAny(u8, line, ", \t");
        const rank = std.fmt.parseInt(i32, it.next() orelse continue, 10) catch continue;
        var off: [3]f32 = undefined;
        var ok = true;
        for (&off) |*v| v.* = std.fmt.parseFloat(f32, std.mem.trimEnd(u8, it.next() orelse {
            ok = false;
            break;
        }, "f")) catch {
            ok = false;
            break;
        };
        if (!ok) continue;
        var slot: Slot = .{ .rank = rank, .offset = off };
        // Then up to seven quoted class letters.
        var k: usize = 0;
        while (it.next()) |tok| {
            if (k == slot.prefs.len) break;
            if (tok.len >= 3 and tok[0] == '\'' and tok[2] == '\'') {
                slot.prefs[k] = tok[1];
                k += 1;
            }
        }
        try slots.append(arena, slot);
    }
    std.mem.sort(Slot, slots.items, {}, struct {
        fn lt(_: void, a: Slot, b: Slot) bool {
            return a.rank < b.rank;
        }
    }.lt);
    return .{ .name = name, .slots = slots.items };
}

pub const Builtin = enum { x, cross, sheet };

/// Slots for the built-in shapes, `n` of them: an X (diagonals from the
/// leader), a cross (lines along both axes) and a sheet (a flat square
/// facing forward).
pub fn builtin(arena: Allocator, shape: Builtin, n: usize) Allocator.Error!Formation {
    const slots = try arena.alloc(Slot, n);
    for (slots, 0..) |*s, i| {
        s.rank = @intCast(i);
        if (i == 0) {
            s.offset = .{ 0, 0, 0 };
            continue;
        }
        const k: f32 = @floatFromInt((i - 1) / 4 + 1);
        const arm = (i - 1) % 4;
        s.offset = switch (shape) {
            .x => .{ if (arm % 2 == 0) k else -k, 0, if (arm < 2) k else -k },
            .cross => switch (arm) {
                0 => .{ k, 0, 0 },
                1 => .{ -k, 0, 0 },
                2 => .{ 0, 0, k },
                else => .{ 0, 0, -k },
            },
            .sheet => blk: {
                const side: usize = @intFromFloat(@ceil(@sqrt(@as(f32, @floatFromInt(n)))));
                const half = @as(f32, @floatFromInt(side - 1)) / 2;
                break :blk .{ @as(f32, @floatFromInt(i % side)) - half, 0, half - @as(f32, @floatFromInt(i / side)) };
            },
        };
    }
    return .{ .name = @tagName(shape), .slots = slots };
}

/// Which slot each ship takes: slots in rank order, each going to the
/// free ship whose class (`shipType` letter, 0 if unknown) comes first in
/// the slot's preferences ('?' matches any; ties: lowest index). Ships
/// beyond the table get the slots again, from the top. `out[i]` is ship
/// i's slot index.
pub fn assign(f: Formation, classes: []const u8, out: []usize) void {
    const n = classes.len;
    var taken: [256]bool = @splat(false);
    const len = @max(f.slots.len, 1);
    var slot_i: usize = 0;
    while (slot_i < n) : (slot_i += 1) {
        const slot = slot_i % len;
        const any: [7]u8 = @splat('?');
        const prefs = if (f.slots.len > 0) f.slots[slot].prefs else any;
        var best: ?usize = null;
        var best_score: usize = std.math.maxInt(usize);
        for (classes, 0..) |c, ship| {
            if (ship >= taken.len or taken[ship]) continue;
            var score: usize = prefs.len + 1;
            for (prefs, 0..) |pref, r| if (pref == '?' or (c != 0 and std.ascii.toUpper(pref) == std.ascii.toUpper(c))) {
                score = r;
                break;
            };
            if (score < best_score) {
                best = ship;
                best_score = score;
            }
        }
        const b = best orelse break;
        taken[b] = true;
        out[b] = slot_i;
    }
}

/// World offsets for `n` ships heading along `forward` (unit vector on the
/// ground plane): slot offsets in spacing units, rotated so z points
/// forward. Slots beyond the table repeat it further back.
pub fn place(f: Formation, n: usize, forward: [2]f32, out: [][3]f32) void {
    for (out[0..n], 0..) |*o, i| o.* = rotate(local(f, i), forward);
}

/// Slot `i`'s offset in world units in the formation's own frame (x right,
/// y up, z forward); slots beyond the table repeat it further back.
pub fn local(f: Formation, i: usize) [3]f32 {
    const len = @max(f.slots.len, 1);
    const s = if (f.slots.len > 0) f.slots[i % len].offset else [3]f32{ 0, 0, 0 };
    const back: f32 = @floatFromInt(i / len);
    return .{ s[0] * spacing, s[1] * spacing, (s[2] - back * 2) * spacing };
}

/// A formation-frame offset turned to face `forward` (unit, ground plane).
pub fn rotate(o: [3]f32, forward: [2]f32) [3]f32 {
    const right: [2]f32 = .{ forward[1], -forward[0] };
    return .{ o[0] * right[0] + o[2] * forward[0], o[1], o[0] * right[1] + o[2] * forward[1] };
}

test "formation files: slot table, ranks, placement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src =
        \\// a comment
        \\int m_formationID = 1;
        \\FormationSpecElement formationSpec[MAX_FORMATION_SIZE] =
        \\{
        \\    1,  0.0,  0.0,  -1.0, 'S', 'F', 'D', 'C', 'B', 'X', '?',
        \\    0,  0.0,  0.0,   0.0, 'S', 'F', 'D', 'C', 'B', 'X', '?',
        \\    2,  1.0,  0.5,   1.0f, 'S', 'F', 'D', 'C', 'B', 'X', '?',
        \\};
    ;
    const f = try parse(arena.allocator(), "test", src);
    try std.testing.expectEqual(@as(usize, 3), f.slots.len);
    try std.testing.expectEqual(@as(i32, 0), f.slots[0].rank);
    try std.testing.expectEqual([3]f32{ 1, 0.5, 1 }, f.slots[2].offset);
    // Heading +x: forward z maps onto x, right onto -z.
    var out: [3][3]f32 = undefined;
    place(f, 3, .{ 1, 0 }, &out);
    try std.testing.expectEqual([3]f32{ 0, 0, 0 }, out[0]);
    try std.testing.expectEqual([3]f32{ -100, 0, 0 }, out[1]);
    try std.testing.expectEqual([3]f32{ 100, 50, -100 }, out[2]);
    // Preferences: the battleship takes the slot that wants 'B' first.
    const pf = try parse(arena.allocator(), "p", "0, 0.0, 0.0, 0.0, 'B', '?'\n1, 1.0, 0.0, 0.0, 'S', '?'\n");
    try std.testing.expectEqual(@as(u8, 'B'), pf.slots[0].prefs[0]);
    var slot_of: [2]usize = undefined;
    assign(pf, &.{ 'S', 'B' }, &slot_of);
    try std.testing.expectEqual([2]usize{ 1, 0 }, slot_of);
    const x = try builtin(arena.allocator(), .x, 5);
    try std.testing.expectEqual([3]f32{ 1, 0, 1 }, x.slots[1].offset);
}
