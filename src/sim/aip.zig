//! AIP files (AI/AIPs/*.aip): C-like settings for a computer player that
//! mission scripts load per team (`AI_Team_Load_AIP`). Two kinds:
//!
//! - build lists: an array of `"odf", count[, base number[, rebuilds]]`
//!   elements (Build_List_Element, Better_..., Mo_Better_..._Element in
//!   Aipdef.h), built in order;
//! - strategies: `int NAME = value;` / `float NAME = value;` settings
//!   (attack force sizes, how many attack goals to run, priorities).
//!
//! A team's plan merges what it loads: a later build list replaces the
//! earlier one, later settings override earlier ones.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const BuildItem = struct {
    odf: []const u8,
    /// How many of it to have, counting the same type earlier in the list.
    count: f32,
    /// For stations: which base (0 = the home base, n = the n-th mining
    /// site).
    base: i32 = 0,
    /// Way_Better_Build_List_Element's m_buildMAX (-1: no limit).
    build_max: i32 = -1,
    /// m_techLevel: positive, the tech level this item reaches; negative,
    /// the highest tech level at which it is still built; 0, any.
    tech_level: i32 = 0,
};

pub const Plan = struct {
    /// Its lists live in an arena (the loader's); saved games read them
    /// into the mission's arena (armada.serial).
    pub const serial_arena = true;

    build_list: []const BuildItem = &.{},
    names: std.ArrayList([]const u8) = .empty,
    values: std.ArrayList(f64) = .empty,

    pub fn get(self: *const Plan, name: []const u8) ?f64 {
        var i = self.names.items.len;
        while (i > 0) {
            i -= 1;
            if (std.ascii.eqlIgnoreCase(self.names.items[i], name)) return self.values.items[i];
        }
        return null;
    }

    pub fn int(self: *const Plan, name: []const u8, default: i64) i64 {
        return if (self.get(name)) |v| @intFromFloat(v) else default;
    }

    /// Adds what `other` sets (its build list, if it has one, replaces
    /// ours).
    pub fn merge(self: *Plan, arena: Allocator, other: Plan) Allocator.Error!void {
        if (other.build_list.len > 0) self.build_list = other.build_list;
        try self.names.appendSlice(arena, other.names.items);
        try self.values.appendSlice(arena, other.values.items);
    }
};

/// Reads an AIP (strings stay in `arena`; `#include`s are ignored: they
/// only bring in the struct definitions).
pub fn parse(arena: Allocator, src: []const u8) Allocator.Error!Plan {
    var plan: Plan = .{};
    var tok: Tokens = .{ .src = src };
    var list: std.ArrayList(BuildItem) = .empty;
    // The last two words (`int NAME`), and whether the declaration being
    // read is a build list array.
    var w_type: ?[]const u8 = null;
    var w_name: ?[]const u8 = null;
    var build_decl = false;
    while (tok.next()) |t| switch (t) {
        .word => |w| {
            w_type = w_name;
            w_name = w;
            if (std.mem.endsWith(u8, w, "Build_List_Element")) build_decl = true;
        },
        // `int NAME = value;` / `float NAME = value;`
        .equals => {
            const ty = w_type orelse "";
            if (w_name != null and (std.mem.eql(u8, ty, "int") or std.mem.eql(u8, ty, "float") or std.mem.eql(u8, ty, "double"))) {
                var sign: f64 = 1;
                var v = tok.next();
                if (v != null and v.? == .minus) {
                    sign = -1;
                    v = tok.next();
                }
                if (v) |x| if (x == .number) {
                    try plan.names.append(arena, w_name.?);
                    try plan.values.append(arena, sign * x.number);
                };
            }
            w_type = null;
            w_name = null;
        },
        // An array of build list elements.
        .lbrace => if (build_decl) {
            var item: ?BuildItem = null;
            var field: usize = 0;
            var sign: f64 = 1;
            while (tok.next()) |x| switch (x) {
                .rbrace => break,
                .string => |str| {
                    if (item) |it| try list.append(arena, it);
                    item = .{ .odf = str, .count = 1 };
                    field = 0;
                    sign = 1;
                },
                .minus => sign = -1,
                .number => |n0| if (item) |*it| {
                    const n = n0 * sign;
                    sign = 1;
                    switch (field) {
                        0 => it.count = @floatCast(n),
                        1 => it.base = @intFromFloat(n),
                        2 => it.build_max = @intFromFloat(n),
                        3 => it.tech_level = @intFromFloat(n),
                        else => {},
                    }
                    field += 1;
                },
                else => {},
            };
            if (item) |it| try list.append(arena, it);
            build_decl = false;
        },
        .semicolon => {
            build_decl = false;
            w_type = null;
            w_name = null;
        },
        else => {
            w_type = null;
            w_name = null;
        },
    };
    plan.build_list = list.items;
    return plan;
}

/// The AIP files of AI/AIPs by name (without ".aip", lower case): what
/// instant action computer players choose from (AI::Choose_AIP_For_Each_
/// Multi_Player_AI). Strings live in the loader's arena.
pub const Library = struct {
    names: []const []const u8 = &.{},
    plans: []const Plan = &.{},

    pub fn get(self: *const Library, name: []const u8) ?*const Plan {
        for (self.names, self.plans) |n, *p| if (std.ascii.eqlIgnoreCase(n, name)) return p;
        return null;
    }
};

/// Reads every `*.aip` in `dir`.
pub fn loadLibrary(arena: Allocator, io: std.Io, dir: std.Io.Dir) !Library {
    var names: std.ArrayList([]const u8) = .empty;
    var plans: std.ArrayList(Plan) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file or !std.ascii.endsWithIgnoreCase(e.name, ".aip")) continue;
        const src = dir.readFileAlloc(io, e.name, arena, .limited(1 << 20)) catch continue;
        const plan = parse(arena, src) catch continue;
        const name = try arena.dupe(u8, e.name[0 .. e.name.len - 4]);
        _ = std.ascii.lowerString(name, name);
        try names.append(arena, name);
        try plans.append(arena, plan);
    }
    return .{ .names = names.items, .plans = plans.items };
}

const Token = union(enum) {
    none,
    word: []const u8,
    string: []const u8,
    number: f64,
    equals,
    minus,
    lbrace,
    rbrace,
    semicolon,
    other,
};

const Tokens = struct {
    src: []const u8,
    i: usize = 0,

    fn next(self: *Tokens) ?Token {
        const s = self.src;
        while (self.i < s.len) {
            const c = s[self.i];
            if (std.ascii.isWhitespace(c)) {
                self.i += 1;
            } else if (c == '/' and self.i + 1 < s.len and s[self.i + 1] == '/') {
                self.i = std.mem.indexOfScalarPos(u8, s, self.i, '\n') orelse s.len;
            } else if (c == '/' and self.i + 1 < s.len and s[self.i + 1] == '*') {
                self.i = if (std.mem.indexOfPos(u8, s, self.i + 2, "*/")) |e| e + 2 else s.len;
            } else if (c == '#') {
                self.i = std.mem.indexOfScalarPos(u8, s, self.i, '\n') orelse s.len;
            } else break;
        }
        if (self.i >= s.len) return null;
        const start = self.i;
        const c = s[self.i];
        self.i += 1;
        switch (c) {
            '"' => {
                const end = std.mem.indexOfScalarPos(u8, s, self.i, '"') orelse s.len;
                self.i = @min(end + 1, s.len);
                return .{ .string = s[start + 1 .. end] };
            },
            '=' => return .equals,
            '-' => return .minus,
            '{' => return .lbrace,
            '}' => return .rbrace,
            ';' => return .semicolon,
            else => {},
        }
        if (std.ascii.isDigit(c) or c == '.') {
            while (self.i < s.len and (std.ascii.isDigit(s[self.i]) or s[self.i] == '.')) self.i += 1;
            const n = std.fmt.parseFloat(f64, s[start..self.i]) catch 0;
            // 1.0f
            if (self.i < s.len and (s[self.i] == 'f' or s[self.i] == 'F')) self.i += 1;
            return .{ .number = n };
        }
        if (std.ascii.isAlphabetic(c) or c == '_') {
            while (self.i < s.len and (std.ascii.isAlphanumeric(s[self.i]) or s[self.i] == '_')) self.i += 1;
            return .{ .word = s[start..self.i] };
        }
        return .other;
    }
};

test "build list and settings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const build =
        \\#include "aipdef.h"
        \\Better_Build_List_Element the_build_list[MAX_ELEMENTS] =
        \\{
        \\    "xbase",  1,0,  // home
        \\    "xminer", 2,1,
        \\    "xwar",   1.5,0,
        \\};
    ;
    const strategy =
        \\int MAX_EXEC_ATTACK_BASE = 0; // no attacks
        \\int min_attack_force = 3;
        \\float some_bonus = -2.5f;
    ;
    var plan = try parse(a, build);
    try std.testing.expectEqual(@as(usize, 3), plan.build_list.len);
    try std.testing.expectEqualStrings("xminer", plan.build_list[1].odf);
    try std.testing.expectEqual(@as(f32, 2), plan.build_list[1].count);
    try std.testing.expectEqual(@as(i32, 1), plan.build_list[1].base);
    try std.testing.expectEqual(@as(f32, 1.5), plan.build_list[2].count);
    try plan.merge(a, try parse(a, strategy));
    try std.testing.expectEqual(@as(usize, 3), plan.build_list.len);
    try std.testing.expectEqual(@as(i64, 0), plan.int("MAX_EXEC_ATTACK_BASE", 1));
    try std.testing.expectEqual(@as(i64, 3), plan.int("min_attack_force", 4));
    try std.testing.expectEqual(@as(?f64, -2.5), plan.get("some_bonus"));
    try plan.merge(a, try parse(a, "int min_attack_force = 6;"));
    try std.testing.expectEqual(@as(i64, 6), plan.int("min_attack_force", 4));
    const better = try parse(a,
        \\Way_Better_Build_List_Element l[2] = {
        \\    "xwar", 2,0, -1, -3,
        \\    "xlab", 1,1, 4, 2,
        \\};
    );
    try std.testing.expectEqual(@as(i32, -1), better.build_list[0].build_max);
    try std.testing.expectEqual(@as(i32, -3), better.build_list[0].tech_level);
    try std.testing.expectEqual(@as(i32, 1), better.build_list[1].base);
    try std.testing.expectEqual(@as(i32, 2), better.build_list[1].tech_level);
}
