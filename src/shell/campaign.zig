//! Single player campaigns: their missions (mshell.set) and the player's
//! progress (save/shell.set), as the game's ShellSettings keeps them.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_missions = 10;

pub const Campaign = enum(u2) { tutorial, federation, klingon, borg };

/// save/shell.set as ShellSettings::Save (0x606010) writes it:
/// - bytes 0..3: mission reached per campaign; 4..7: complete flags;
/// - byte 8: 0; byte 9: ShellSettings+0; byte 10: 0;
/// - byte 11: the current campaign; byte 12: 0;
/// - byte 13: GameSpy login flag, then (when set) 64 + 64 + 128 bytes;
/// - the 64-byte multiplayer name.
pub const file_size = 14 + 64;
const current_offset = 11;
const name_offset = 14;

/// The player's name from shell.set (after the GameSpy login, when the
/// file has one); "Player" when there is none. The game's chat prompt is
/// this name followed by ": ".
pub fn playerName(bytes: []const u8) []const u8 {
    const login = bytes.len > 13 and bytes[13] != 0;
    const at: usize = if (login) name_offset + 256 else name_offset;
    if (bytes.len < at + 64) return "Player";
    const field = bytes[at..][0..64];
    const name = field[0 .. std.mem.indexOfScalar(u8, field, 0) orelse 64];
    return if (name.len == 0) "Player" else name;
}

/// Campaign progress from save/shell.set.
pub const Progress = struct {
    /// Index of the furthest mission reached, per campaign.
    reached: [4]u8 = @splat(0),
    complete: [4]bool = @splat(false),
    /// The campaign last played (ShellSettings+4; 1 when new).
    current: u8 = 1,

    pub fn parse(bytes: []const u8) Progress {
        var p: Progress = .{};
        if (bytes.len >= 4) @memcpy(&p.reached, bytes[0..4]);
        if (bytes.len >= 8) for (&p.complete, bytes[4..8]) |*c, b| {
            c.* = b != 0;
        };
        if (bytes.len > current_offset) p.current = bytes[current_offset];
        return p;
    }

    /// The file with this progress. Everything else (name, login) comes
    /// from `previous`, the file as read, when it looks whole; else a new
    /// file with the name "Player".
    pub fn serialize(self: Progress, arena: Allocator, previous: []const u8) ![]u8 {
        const out = if (previous.len >= file_size) try arena.dupe(u8, previous) else blk: {
            const b = try arena.alloc(u8, file_size);
            @memset(b, 0);
            @memcpy(b[name_offset..][0..6], "Player");
            break :blk b;
        };
        @memcpy(out[0..4], &self.reached);
        for (out[4..8], self.complete) |*b, c| b.* = @intFromBool(c);
        out[current_offset] = self.current;
        return out;
    }

    pub const Next = union(enum) {
        /// Back to the shell.
        shell,
        /// Load mission k of the same campaign at once.
        mission: usize,
    };

    /// A mission ended. A win at the furthest mission reached moves on
    /// (do_success_mission 0x6079d0, AdvanceOneMission 0x6065d0): to the
    /// next mission, which the game then loads straight away (Program::
    /// MainLoop), or, after the last of `count`, the campaign is complete
    /// (opening the next campaign) and the shell comes back. Replays and
    /// losses change nothing.
    pub fn finish(self: *Progress, c: Campaign, k: usize, count: usize, won: bool) Next {
        const i = @backingInt(c);
        self.current = i;
        if (!won or k != self.reached[i]) return .shell;
        if (k + 1 >= count) {
            self.complete[i] = true;
            return .shell;
        }
        self.reached[i] += 1;
        return .{ .mission = k + 1 };
    }

    /// The MODUSOPERANDI cheat (ShellSettings::GiveAllMissions 0x605fe0):
    /// every campaign complete, at its last mission. `counts` are the
    /// campaigns' mission counts.
    pub fn giveAll(self: *Progress, counts: [4]usize) void {
        for (&self.reached, &self.complete, counts) |*r, *c, n| {
            r.* = @intCast(@min(@max(n, 1) - 1, 255));
            c.* = true;
        }
    }

    /// The LINUSISAD00D cheat (ShellSettings::AdvanceOneMission 0x6065d0):
    /// campaign `c` reaches its next mission (true); at its last one it is
    /// complete instead, and the first campaign not complete becomes the
    /// current one (false).
    pub fn advanceOne(self: *Progress, c: Campaign, count: usize) bool {
        const i = @backingInt(c);
        if (self.reached[i] + 1 < count) {
            self.reached[i] += 1;
            return true;
        }
        self.complete[i] = true;
        for (self.complete, 0..) |done, k| if (!done) {
            self.current = @intCast(k);
            break;
        };
        return false;
    }

    /// Tutorial and Federation are always open; the others once the
    /// campaign before them is complete.
    pub fn unlocked(self: Progress, c: Campaign) bool {
        const i = @backingInt(c);
        return i < 2 or self.complete[i - 1];
    }

    /// Mission `k` of `c` can be chosen: every tutorial, and in a campaign
    /// the missions up to the furthest reached.
    pub fn open(self: Progress, c: Campaign, k: usize) bool {
        return c == .tutorial or k <= self.reached[@backingInt(c)];
    }
};

/// The missions of each campaign from mshell.set: one mission per line,
/// "/" starts a comment line, a line starting with "-" ends a campaign
/// (tutorials, Federation, Klingon, Borg). At most ten per campaign.
pub fn parseMissions(arena: Allocator, src: []const u8) ![4][]const []const u8 {
    var out: [4][]const []const u8 = @splat(&.{});
    var cur: std.ArrayList([]const u8) = .empty;
    var c: usize = 0;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '/') continue;
        if (line[0] == '-') {
            if (c < 4) out[c] = try cur.toOwnedSlice(arena);
            c += 1;
            continue;
        }
        if (cur.items.len < max_missions) try cur.append(arena, line);
    }
    if (c < 4) out[c] = try cur.toOwnedSlice(arena);
    return out;
}

test Progress {
    const p = Progress.parse(&.{ 0, 0, 0, 0, 1, 1, 0, 0, 0, 1 });
    try std.testing.expect(p.unlocked(.federation));
    try std.testing.expect(p.unlocked(.klingon));
    try std.testing.expect(!p.unlocked(.borg));
    try std.testing.expect(p.open(.federation, 0));
    try std.testing.expect(!p.open(.federation, 1));
    try std.testing.expect(p.open(.tutorial, 5));
}

test "finishing missions" {
    var p: Progress = .{};
    try std.testing.expectEqual(Progress.Next{ .mission = 1 }, p.finish(.federation, 0, 3, true));
    try std.testing.expectEqual(@as(u8, 1), p.reached[1]);
    // A replay or a loss: nothing changes.
    try std.testing.expectEqual(Progress.Next.shell, p.finish(.federation, 0, 3, true));
    try std.testing.expectEqual(Progress.Next.shell, p.finish(.federation, 1, 3, false));
    try std.testing.expectEqual(@as(u8, 1), p.reached[1]);
    _ = p.finish(.federation, 1, 3, true);
    try std.testing.expect(!p.unlocked(.klingon));
    try std.testing.expectEqual(Progress.Next.shell, p.finish(.federation, 2, 3, true));
    try std.testing.expect(p.unlocked(.klingon));
    try std.testing.expectEqual(@as(u8, 2), p.reached[1]);

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fresh = try p.serialize(arena.allocator(), "");
    try std.testing.expectEqual(file_size, fresh.len);
    const back = Progress.parse(fresh);
    try std.testing.expectEqual(p.reached, back.reached);
    try std.testing.expectEqual(p.complete, back.complete);
    try std.testing.expectEqual(@as(u8, 1), back.current);
    // The rest of an existing file is kept.
    var old: [file_size]u8 = @splat(0);
    @memcpy(old[name_offset..][0..3], "Ann");
    const kept = try p.serialize(arena.allocator(), &old);
    try std.testing.expectEqualStrings("Ann", kept[name_offset..][0..3]);
    try std.testing.expectEqualStrings("Ann", playerName(kept));
    try std.testing.expectEqualStrings("Player", playerName(fresh));
    try std.testing.expectEqualStrings("Player", playerName(""));
}

test "the campaign cheats" {
    var p: Progress = .{};
    try std.testing.expect(p.advanceOne(.federation, 3));
    try std.testing.expect(p.advanceOne(.federation, 3));
    try std.testing.expectEqual(@as(u8, 2), p.reached[1]);
    try std.testing.expect(!p.unlocked(.klingon));
    // At the last mission: the campaign is complete instead.
    try std.testing.expect(!p.advanceOne(.federation, 3));
    try std.testing.expectEqual(@as(u8, 2), p.reached[1]);
    try std.testing.expect(p.unlocked(.klingon));
    var q: Progress = .{};
    q.giveAll(.{ 6, 10, 10, 10 });
    try std.testing.expectEqual([4]u8{ 5, 9, 9, 9 }, q.reached);
    try std.testing.expect(q.unlocked(.borg));
    try std.testing.expect(q.open(.borg, 9));
}

test parseMissions {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const m = try parseMissions(arena.allocator(), "// note\r\nt1\r\nt2\r\n-\r\nf1\r\n-\r\nk1\r\n-\r\nb1\r\nb2\r\n-\r\n");
    try std.testing.expectEqual(2, m[0].len);
    try std.testing.expectEqualStrings("f1", m[1][0]);
    try std.testing.expectEqualStrings("b2", m[3][1]);
}
