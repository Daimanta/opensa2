//! Tech trees (`techtree/*.tt`): which ODFs can be built and what each one
//! requires.
//!
//!     #include tech1.tt                     // base tree, then overrides
//!     fconst.odf    1 fbase.odf             // needs one building
//!     fyard2.odf    2 fyard.odf fresear.odf // needs both
//!     fbase.odf     0                       // always buildable
//!     bcruise3.odf -1                       // impossible; blocks dependants
//!     gTechAssimBeam -2                     // impossible, dependants allowed
//!
//! Later lines (including those after an include) replace earlier entries
//! for the same ODF. Names compare case-insensitively; ".odf" is optional.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Requirement = union(enum) {
    /// Buildable once all of these exist (empty: always buildable).
    requires: []const []const u8,
    /// -1: cannot be built; anything depending on it cannot be either.
    impossible,
    /// -2: cannot be built, but dependants are unaffected.
    impossible_keep_dependants,
};

pub const Entry = struct {
    odf: []const u8,
    requirement: Requirement,
    file: []const u8,
    line: u32,
};

pub const Warning = struct {
    pub const Kind = enum {
        /// The count disagrees with the number of names that follow.
        count_mismatch,
        bad_count,
        missing_include,
        include_too_deep,
    };
    kind: Kind,
    file: []const u8,
    line: u32,
};

pub const IncludeResolver = struct {
    context: *anyopaque,
    read: *const fn (context: *anyopaque, name: []const u8) ?[]const u8,
};

pub const TechTree = struct {
    /// Final entries in first-definition order.
    entries: std.ArrayList(Entry) = .empty,
    /// Lowercased ODF name without ".odf" -> index in `entries`.
    index: std.StringHashMapUnmanaged(usize) = .empty,
    warnings: std.ArrayList(Warning) = .empty,

    pub fn get(self: *const TechTree, odf: []const u8) ?*const Entry {
        var buf: [128]u8 = undefined;
        const key = normalise(&buf, odf) orelse return null;
        const i = self.index.get(key) orelse return null;
        return &self.entries.items[i];
    }
};

fn normalise(buf: []u8, odf: []const u8) ?[]const u8 {
    var name = odf;
    if (std.ascii.endsWithIgnoreCase(name, ".odf")) name = name[0 .. name.len - 4];
    if (name.len > buf.len) return null;
    return std.ascii.lowerString(buf[0..name.len], name);
}

const max_include_depth = 8;

pub fn parse(
    arena: Allocator,
    tree: *TechTree,
    name: []const u8,
    source: []const u8,
    resolver: ?IncludeResolver,
) Allocator.Error!void {
    return parseDepth(arena, tree, name, source, resolver, 0);
}

fn parseDepth(
    arena: Allocator,
    tree: *TechTree,
    name: []const u8,
    source: []const u8,
    resolver: ?IncludeResolver,
    depth: usize,
) Allocator.Error!void {
    var line_no: u32 = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        line_no += 1;
        var line = raw;
        if (std.mem.indexOf(u8, line, "//")) |c| line = line[0..c];
        line = std.mem.trim(u8, line, " \t\r");
        if (line.len == 0) continue;

        if (line[0] == '#') {
            if (!std.mem.startsWith(u8, line, "#include")) continue;
            const inc = std.mem.trim(u8, line["#include".len..], " \t\"<>");
            if (depth >= max_include_depth) {
                try tree.warnings.append(arena, .{ .kind = .include_too_deep, .file = name, .line = line_no });
                continue;
            }
            const src = if (resolver) |r| r.read(r.context, inc) else null;
            if (src) |s| {
                try parseDepth(arena, tree, inc, s, resolver, depth + 1);
            } else {
                try tree.warnings.append(arena, .{ .kind = .missing_include, .file = name, .line = line_no });
            }
            continue;
        }

        var it = std.mem.tokenizeAny(u8, line, " \t");
        const odf = it.next().?;
        const count_text = it.next() orelse "0";
        const count = std.fmt.parseInt(i32, count_text, 10) catch {
            try tree.warnings.append(arena, .{ .kind = .bad_count, .file = name, .line = line_no });
            continue;
        };
        var deps: std.ArrayList([]const u8) = .empty;
        while (it.next()) |dep| try deps.append(arena, dep);

        const requirement: Requirement = switch (count) {
            -1 => .impossible,
            -2 => .impossible_keep_dependants,
            else => blk: {
                if (count < 0) {
                    try tree.warnings.append(arena, .{ .kind = .bad_count, .file = name, .line = line_no });
                    continue;
                }
                if (@as(usize, @intCast(count)) != deps.items.len)
                    try tree.warnings.append(arena, .{ .kind = .count_mismatch, .file = name, .line = line_no });
                break :blk .{ .requires = deps.items };
            },
        };

        var buf: [128]u8 = undefined;
        const key = try arena.dupe(u8, normalise(&buf, odf) orelse continue);
        const entry: Entry = .{ .odf = odf, .requirement = requirement, .file = name, .line = line_no };
        const gop = try tree.index.getOrPut(arena, key);
        if (gop.found_existing) {
            tree.entries.items[gop.value_ptr.*] = entry;
        } else {
            gop.value_ptr.* = tree.entries.items.len;
            try tree.entries.append(arena, entry);
        }
    }
}

const testing = std.testing;

test "entries, overrides and includes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const Files = struct {
        fn read(_: *anyopaque, name: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, name, "tech1.tt"))
                return "// base\r\nfbase.odf 0\r\nfyard2.odf  2 fyard.odf fresear.odf  // advanced\r\nbcruise3.odf 1 byard.odf\r\n";
            return null;
        }
    };
    var dummy: u8 = 0;
    var tree: TechTree = .{};
    const src =
        \\#include tech1.tt
        \\bcruise3.odf -1        // override
        \\gTechAssimBeam -2
        \\broken.odf 2 one.odf
        \\#include missing.tt
    ;
    try parse(arena_state.allocator(), &tree, "a2_borg01.tt", src, .{ .context = &dummy, .read = Files.read });

    try testing.expectEqual(@as(usize, 5), tree.entries.items.len);
    try testing.expectEqual(@as(usize, 0), tree.get("FBASE").?.requirement.requires.len);
    try testing.expectEqual(@as(usize, 2), tree.get("fyard2.odf").?.requirement.requires.len);
    try testing.expectEqual(Requirement.impossible, tree.get("bcruise3").?.requirement);
    try testing.expectEqual(Requirement.impossible_keep_dependants, tree.get("gtechassimbeam").?.requirement);
    try testing.expectEqual(@as(usize, 2), tree.warnings.items.len);
    try testing.expectEqual(Warning.Kind.count_mismatch, tree.warnings.items[0].kind);
    try testing.expectEqual(Warning.Kind.missing_include, tree.warnings.items[1].kind);
}
