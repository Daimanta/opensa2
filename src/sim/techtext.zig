//! The Technology Tree window's text (TechnologyTree::ToText 0x49a110 and
//! its TechInfo helpers 0x49aa50-0x49b470). See docs/re/techtree.md.
//!
//! The tree is drawn as text in a fixed-width font:
//!
//!     Starbase---Pulse Cannon
//!              |-Shipyard---Defiant Class
//!              |          \-(Research Facility)
//!              |             \-*Akira Class
//!              \-Construction Ship
//!
//! - Each item hangs under the prerequisite with the highest level (its
//!   parent). Its other prerequisites are secondary parents.
//! - Children with secondary parents are gathered under a group line per
//!   set of them: "(Research Facility)", then the children.
//! - "*" marks what cannot be built yet (a prerequisite missing).
//! - Only the player's race shows; the roots (level 0) come in the order
//!   of the sorted items, each after an empty line.

const std = @import("std");
const Allocator = std.mem.Allocator;
const odf = @import("../formats/odf.zig");
const tt = @import("../formats/tt.zig");

/// What an item's ODF is (TechInfo+0x20): a game object, a weapon, or
/// neither.
pub const Kind = enum(u8) { craft = 0, weapon = 1, unknown = 2 };

/// A TechItem with what TechInfo takes from its ODF.
pub const Item = struct {
    /// Lowercased ODF name without ".odf".
    key: []const u8,
    /// `unitName` (crafts) or `wpnName` (weapons), at most 31 characters.
    name: []const u8 = "",
    kind: Kind = .unknown,
    /// The ODF's `race` (crafts).
    race: ?[]const u8 = null,
    /// No `physicsFile` (research pods and the like): these sort first.
    no_physics: bool = false,
    /// In the tree and not ruled out (-1, -2, or depending on a -1).
    possible: bool = false,
    /// Possible and every prerequisite exists (else drawn with "*").
    available: bool = false,
    /// Indices of the items it needs, in file order.
    prereqs: []const u32 = &.{},
    /// Indices of the items that need it, in the order they were added.
    dependents: []const u32 = &.{},
};

const group_kind: u8 = 3;

const Info = struct {
    name: []const u8 = "",
    kind: u8,
    race: ?[]const u8 = null,
    level: i32 = -1,
    parent: ?u32 = null,
    secondaries: std.ArrayList(u32) = .empty,
    children: std.ArrayList(u32) = .empty,
    /// Printing its last child (TechInfo+0x49).
    last: bool = false,
    no_physics: bool = false,
    item: ?u32 = null,
};

const Tree = struct {
    a: Allocator,
    items: []const Item,
    infos: std.ArrayList(Info),

    fn info(self: *Tree, i: u32) *Info {
        return &self.infos.items[i];
    }

    /// TechInfo::mSetRaces: an unset race spreads to everything linked.
    fn setRaces(self: *Tree, i: u32, race: []const u8) void {
        if (self.info(i).race != null) return;
        self.info(i).race = race;
        const it = self.items[i];
        for (it.prereqs) |p| self.setRaces(p, race);
        for (it.dependents) |d| self.setRaces(d, race);
    }

    /// TechInfo::mDependentOn.
    fn dependentOn(self: *Tree, i: u32, x: u32) bool {
        const n = self.info(i);
        if (n.parent) |p| {
            if (p == x or self.dependentOn(p, x)) return true;
        }
        for (n.secondaries.items) |s| {
            if (s == x or self.dependentOn(s, x)) return true;
        }
        return false;
    }

    fn sortSecondaries(self: *Tree, i: u32) void {
        // sSortSecondaryParents compares the TechInfo addresses: item order.
        std.mem.sort(u32, self.info(i).secondaries.items, {}, std.sort.asc(u32));
    }

    /// The level and parent from the prerequisites: the first with the
    /// highest level is the parent.
    fn pickParent(self: *Tree, i: u32) void {
        const it = self.items[i];
        self.info(i).parent = null;
        for (it.prereqs) |p| {
            if (!self.items[p].possible) continue;
            const l = self.findMaxLevel(p);
            if (l > self.info(i).level) {
                self.info(i).level = l;
                self.info(i).parent = p;
            }
        }
        self.info(i).level += 1;
        if (self.info(i).parent) |p| self.info(p).children.append(self.a, i) catch {};
    }

    /// TechInfo::FindMaxLevel: computes the level on first use.
    fn findMaxLevel(self: *Tree, i: u32) i32 {
        if (!self.items[i].possible) return -1;
        if (self.info(i).level > -1) return self.info(i).level;
        self.pickParent(i);
        const parent = self.info(i).parent;
        for (self.items[i].prereqs) |p| {
            if (!self.items[p].possible or parent == p) continue;
            if (parent) |par| {
                if (self.info(par).parent) |pp| {
                    if (pp == p or self.dependentOn(pp, p)) continue;
                }
                const skip = for (self.info(par).secondaries.items) |s| {
                    if (s == p or self.dependentOn(s, p)) break true;
                } else false;
                if (skip) continue;
            }
            self.info(i).secondaries.append(self.a, p) catch {};
        }
        self.sortSecondaries(i);
        return self.info(i).level;
    }

    /// sSortChildren: no physics first, then by kind, then by name (a
    /// group by its first child's first secondary parent).
    fn sortChildren(self: *Tree, list: []u32) void {
        std.mem.sort(u32, list, self, struct {
            fn key(t: *Tree, i: u32) i32 {
                const n = t.info(i);
                return if (n.no_physics) -1 else n.kind;
            }
            fn groupName(t: *Tree, i: u32) []const u8 {
                const first = t.info(i).children.items[0];
                return t.info(t.info(first).secondaries.items[0]).name;
            }
            fn lessThan(t: *Tree, x: u32, y: u32) bool {
                const kx = key(t, x);
                const ky = key(t, y);
                if (kx != ky) return kx < ky;
                if (t.info(x).kind == group_kind) return std.ascii.lessThanIgnoreCase(groupName(t, x), groupName(t, y));
                return std.ascii.lessThanIgnoreCase(t.info(x).name, t.info(y).name);
            }
        }.lessThan);
    }

    fn sameSecondaries(self: *Tree, x: u32, y: u32) bool {
        return std.mem.eql(u32, self.info(x).secondaries.items, self.info(y).secondaries.items);
    }

    /// TechInfo::CreateSecondaries: children sharing their secondary
    /// parents go under a group node.
    fn createSecondaries(self: *Tree, i: u32) void {
        if (self.info(i).children.items.len == 0) return;
        while (true) {
            const kids = &self.info(i).children;
            const k = for (kids.items, 0..) |c, j| {
                if (self.info(c).secondaries.items.len > 0) break j;
            } else {
                self.sortChildren(self.info(i).children.items);
                return;
            };
            const c = kids.items[k];
            _ = kids.swapRemove(k);
            const g: u32 = @intCast(self.infos.items.len);
            self.infos.append(self.a, .{ .kind = group_kind }) catch return;
            self.info(g).children.append(self.a, c) catch {};
            self.info(c).parent = g;
            var j: usize = 0;
            while (j < self.info(i).children.items.len) {
                const other = self.info(i).children.items[j];
                if (self.sameSecondaries(other, c)) {
                    self.info(g).children.append(self.a, other) catch {};
                    self.info(other).parent = g;
                    _ = self.info(i).children.swapRemove(j);
                    continue;
                }
                j += 1;
            }
            self.info(i).children.append(self.a, g) catch {};
            self.info(g).parent = i;
            self.sortChildren(self.info(g).children.items);
        }
    }

    /// The characters a name takes ("*" included).
    fn nameLen(self: *Tree, i: u32) usize {
        const n = self.info(i);
        const star: usize = if (n.item) |it| (if (self.items[it].available) 0 else 1) else 0;
        return n.name.len + star;
    }

    fn spaces(out: *std.ArrayList(u8), a: Allocator, n: usize) void {
        out.appendNTimes(a, ' ', n) catch {};
    }

    /// TechInfo::mPrintNextLine: the columns of `i` and its ancestors.
    fn printNextLine(self: *Tree, out: *std.ArrayList(u8), i: u32) void {
        const n = self.info(i);
        if (n.parent) |p| self.printNextLine(out, p);
        if (n.kind != group_kind) spaces(out, self.a, self.nameLen(i));
        out.appendSlice(self.a, if (n.last) "   " else " | ") catch {};
    }

    fn printName(self: *Tree, out: *std.ArrayList(u8), i: u32) void {
        const n = self.info(i);
        if (n.item) |it| if (!self.items[it].available) out.append(self.a, '*') catch {};
        out.appendSlice(self.a, n.name) catch {};
    }

    /// The line start under `i`'s parent: its ancestors' columns.
    fn printParentLine(self: *Tree, out: *std.ArrayList(u8), i: u32) void {
        const p = self.info(i).parent orelse return;
        if (self.info(p).parent) |pp| self.printNextLine(out, pp);
        if (self.info(p).kind != group_kind) spaces(out, self.a, self.nameLen(p));
        out.appendSlice(self.a, if (self.info(p).last) "   " else " | ") catch {};
    }

    /// The children loop shared by ToText and PrintGraph.
    fn printChildren(self: *Tree, out: *std.ArrayList(u8), i: u32) void {
        const count = self.info(i).children.items.len;
        for (0..count) |k| {
            self.info(i).last = k == count - 1;
            if (k > 0) {
                out.append(self.a, '\n') catch {};
                self.printParentLine(out, i);
                if (self.info(i).kind != group_kind) spaces(out, self.a, self.nameLen(i));
            }
            if (k > 0 or self.info(i).kind == group_kind)
                out.appendSlice(self.a, if (self.info(i).last) " \\-" else " |-") catch {};
            self.printGraph(out, self.info(i).children.items[k]);
        }
    }

    /// TechInfo::PrintGraph.
    fn printGraph(self: *Tree, out: *std.ArrayList(u8), i: u32) void {
        if (self.info(i).kind == group_kind) {
            const first = self.info(i).children.items[0];
            for (self.info(first).secondaries.items) |s| {
                out.append(self.a, '(') catch {};
                self.printName(out, s);
                out.appendSlice(self.a, ")\n") catch {};
                self.printParentLine(out, i);
            }
        } else {
            self.printName(out, i);
            if (self.info(i).children.items.len == 0) return;
            out.appendSlice(self.a, "---") catch {};
        }
        self.printChildren(out, i);
    }
};

/// TechnologyTree::ToText for a player of `race`: the tree as text, lines
/// ending in "\n".
pub fn toText(a: Allocator, items: []const Item, race: []const u8) ![]u8 {
    var t: Tree = .{ .a = a, .items = items, .infos = .empty };
    try t.infos.ensureTotalCapacity(a, items.len);
    for (items, 0..) |it, i| t.infos.appendAssumeCapacity(.{
        .name = it.name,
        .kind = @backingInt(it.kind),
        .no_physics = it.no_physics,
        .item = @intCast(i),
    });
    // mComputeTechInfo: races from the crafts, spread along the links;
    // a weapon takes its first prerequisite's.
    for (items, 0..) |it, i| {
        if (it.kind != .craft) continue;
        const r = it.race orelse continue;
        t.info(@intCast(i)).race = r;
        for (it.prereqs) |p| t.setRaces(p, r);
        for (it.dependents) |d| t.setRaces(d, r);
    }
    for (items, 0..) |it, i| {
        if (it.kind != .weapon) continue;
        t.info(@intCast(i)).race = if (it.prereqs.len > 0) t.info(it.prereqs[0]).race else null;
    }
    for (items, 0..) |it, idx| {
        const i: u32 = @intCast(idx);
        if (t.info(i).level != -1 or !it.possible or !isRace(t.info(i).race, race)) continue;
        t.pickParent(i);
        const parent = t.info(i).parent;
        for (it.prereqs) |p| {
            if (!items[p].possible or parent == p) continue;
            if (parent) |par| if (t.dependentOn(par, p)) continue;
            try t.info(i).secondaries.append(a, p);
        }
        t.sortSecondaries(i);
    }
    for (items, 0..) |it, idx| {
        const i: u32 = @intCast(idx);
        if (t.info(i).level > -1 and it.possible and isRace(t.info(i).race, race)) t.createSecondaries(i);
    }
    var out: std.ArrayList(u8) = .empty;
    for (0..items.len) |idx| {
        const i: u32 = @intCast(idx);
        if (t.info(i).level != 0 or !isRace(t.info(i).race, race)) continue;
        try out.append(a, '\n');
        t.printName(&out, i);
        if (t.info(i).children.items.len > 0) try out.appendSlice(a, "---");
        t.printChildren(&out, i);
    }
    return out.items;
}

fn isRace(r: ?[]const u8, race: []const u8) bool {
    const x = r orelse return false;
    return std.ascii.eqlIgnoreCase(x, race);
}

/// The items of `tree` in TechnologyTree order (sorted by ODF name), with
/// their names and races from `db`. `ctx.exists(key)` says whether the
/// player has one of that type.
/// - A -1 entry rules out itself and everything depending on it; -2 only
///   itself. A name that never gets a line of its own is not possible.
/// - An item is available when possible and every prerequisite exists.
pub fn build(a: Allocator, tree: *const tt.TechTree, db: ?*odf.Database, ctx: anytype) ![]Item {
    var keys: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (tree.entries.items) |e| {
        try keys.put(a, try stemLower(a, e.odf), {});
        switch (e.requirement) {
            .requires => |names| for (names) |n| try keys.put(a, try stemLower(a, n), {}),
            else => {},
        }
    }
    // stricmp order of the names with ".odf": the stems, a stem before
    // its longer relatives ("." sorts before letters and digits).
    const sorted = try a.dupe([]const u8, keys.keys());
    std.mem.sort([]const u8, sorted, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            const n = @min(x.len, y.len);
            for (x[0..n], y[0..n]) |cx, cy| if (cx != cy) return cx < cy;
            if (x.len == y.len) return false;
            // ".odf" follows the shorter one.
            const rest = if (x.len < y.len) y[n] else x[n];
            return if (x.len < y.len) '.' < rest else rest < '.';
        }
    }.lessThan);
    var index: std.StringHashMapUnmanaged(u32) = .empty;
    for (sorted, 0..) |k, i| try index.put(a, k, @intCast(i));
    const items = try a.alloc(Item, sorted.len);
    const prereqs = try a.alloc(std.ArrayList(u32), sorted.len);
    const dependents = try a.alloc(std.ArrayList(u32), sorted.len);
    for (items, sorted, prereqs, dependents) |*it, k, *p, *d| {
        it.* = .{ .key = k };
        p.* = .empty;
        d.* = .empty;
    }
    var ruled_out: std.ArrayList(u32) = .empty;
    for (tree.entries.items) |e| {
        const i = index.get(try stemLower(a, e.odf)).?;
        items[i].possible = true;
        switch (e.requirement) {
            .requires => |names| for (names) |n| {
                const p = index.get(try stemLower(a, n)).?;
                if (std.mem.indexOfScalar(u32, prereqs[i].items, p) == null) try prereqs[i].append(a, p);
                if (std.mem.indexOfScalar(u32, dependents[p].items, i) == null) try dependents[p].append(a, i);
            },
            .impossible => try ruled_out.append(a, i),
            .impossible_keep_dependants => items[i].possible = false,
        }
    }
    for (items, prereqs, dependents) |*it, p, d| {
        it.prereqs = p.items;
        it.dependents = d.items;
    }
    // mMakeMeAndAllDependentOnMeImpossible.
    while (ruled_out.pop()) |i| {
        if (!items[i].possible) continue;
        items[i].possible = false;
        for (items[i].dependents) |d| try ruled_out.append(a, d);
    }
    for (items) |*it| {
        it.available = it.possible and for (it.prereqs) |p| {
            if (!ctx.exists(items[p].key)) break false;
        } else true;
        const d = db orelse continue;
        var obj = d.resolve(a, it.key) catch continue;
        if (obj.getString("unitName")) |n| {
            it.kind = .craft;
            it.name = n[0..@min(n.len, 31)];
            it.race = obj.getString("race");
            const phys = obj.getString("physicsFile") orelse "";
            it.no_physics = phys.len == 0;
        } else if (obj.getString("wpnName")) |n| {
            it.kind = .weapon;
            it.name = n[0..@min(n.len, 31)];
        }
    }
    return items;
}

fn stemLower(a: Allocator, name: []const u8) ![]const u8 {
    const s = if (std.ascii.endsWithIgnoreCase(name, ".odf")) name[0 .. name.len - 4] else name;
    return std.ascii.allocLowerString(a, s);
}

test "a small tree: parents, groups and stars" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // base -> yard, base -> lab; ship needs yard and lab; scout needs yard.
    const items = [_]Item{
        .{ .key = "base", .name = "Base", .kind = .craft, .race = "fed", .possible = true, .available = true, .dependents = &.{ 1, 3 } },
        .{ .key = "lab", .name = "Lab", .kind = .craft, .race = "fed", .possible = true, .available = true, .prereqs = &.{0}, .dependents = &.{2} },
        .{ .key = "ship", .name = "Ship", .kind = .craft, .race = "fed", .possible = true, .prereqs = &.{ 3, 1 } },
        .{ .key = "yard", .name = "Yard", .kind = .craft, .race = "fed", .possible = true, .available = true, .prereqs = &.{0}, .dependents = &.{ 2, 4 } },
        .{ .key = "zscout", .name = "Scout", .kind = .craft, .race = "fed", .possible = true, .available = true, .prereqs = &.{3} },
    };
    const text = try toText(a, &items, "fed");
    try std.testing.expectEqualStrings("\nBase---Lab\n" ++
        "     \\-Yard---Scout\n" ++
        "            \\-(Lab)\n" ++
        "               \\-*Ship", text);
}
