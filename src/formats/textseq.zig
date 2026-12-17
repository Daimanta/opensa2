//! Text sequences (the game's ST3D_TextSequence, used for Credits.txt):
//! pages of centred text shown one after another, each fading in, held,
//! then fading out; the sequence starts again after the last page.
//!
//! The file is read line by line. Lines starting with a command set the
//! values used by the pages that follow:
//! - `@colour=(r,g,b)`: text colour (default white);
//! - `@font=n`: 1 title font, 2 big font, others the default font (default 2);
//! - `@hold=s`: seconds fully shown (default 2);
//! - `@loc=(x,y)`: centre of the text on a 1600x1200 screen (default 0,0);
//! - `@cls`: ends the page.
//! Other lines are appended to the page's text as they are, and an empty
//! line adds a line break (so text lines are separated by blank lines).
//! A page also ends when its text would pass 2000 characters, and at the
//! end of the file.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Page = struct {
    text: []const u8,
    font: i32,
    colour: [3]f32,
    hold: f32,
    loc: [2]f32,
};

const max_text = 2000;

pub fn parse(arena: Allocator, src: []const u8) Allocator.Error![]Page {
    var pages: std.ArrayList(Page) = .empty;
    var text: std.ArrayList(u8) = .empty;
    var colour: [3]f32 = .{ 1, 1, 1 };
    var font: i32 = 2;
    var hold: f32 = 2;
    var loc: [2]f32 = .{ 0, 0 };
    // A final line break does not start another line.
    const body = if (std.mem.endsWith(u8, src, "\n")) src[0 .. src.len - 1] else src;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const word = std.mem.trimStart(u8, line, " \t");
        if (startsWithIgnoreCase(word, "@colour")) {
            const v = numbers(3, word);
            colour = .{ v[0], v[1], v[2] };
        } else if (startsWithIgnoreCase(word, "@cls")) {
            try addPage(arena, &pages, &text, font, colour, hold, loc);
        } else if (startsWithIgnoreCase(word, "@font")) {
            font = @intFromFloat(numbers(1, word)[0]);
        } else if (startsWithIgnoreCase(word, "@hold")) {
            hold = numbers(1, word)[0];
        } else if (startsWithIgnoreCase(word, "@loc")) {
            loc = numbers(2, word);
        } else {
            const add = if (line.len == 0) "\n" else line;
            if (text.items.len + add.len > max_text) try addPage(arena, &pages, &text, font, colour, hold, loc);
            try text.appendSlice(arena, add);
        }
    }
    try addPage(arena, &pages, &text, font, colour, hold, loc);
    return pages.items;
}

fn addPage(arena: Allocator, pages: *std.ArrayList(Page), text: *std.ArrayList(u8), font: i32, colour: [3]f32, hold: f32, loc: [2]f32) !void {
    try pages.append(arena, .{ .text = try arena.dupe(u8, text.items), .font = font, .colour = colour, .hold = hold, .loc = loc });
    text.clearRetainingCapacity();
}

fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

/// The first `n` numbers after the '=' of a command line (0 if missing).
fn numbers(comptime n: usize, line: []const u8) [n]f32 {
    var out: [n]f32 = @splat(0);
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return out;
    var it = std.mem.tokenizeAny(u8, line[eq + 1 ..], "(), \t");
    for (&out) |*v| v.* = std.fmt.parseFloat(f32, it.next() orelse break) catch 0;
    return out;
}

/// Seconds before the first page, and between a page's end and the next.
pub const gap = 3;

/// Plays a sequence: at most one page is shown at a time.
pub const Player = struct {
    pages: []const Page,
    /// Index of the next page to start.
    next: usize = 0,
    /// When the next page starts (null: once the current one has ended).
    next_at: ?f32 = gap,
    /// The page shown and when it started.
    current: ?struct { page: usize, start: f32 } = null,

    pub const Shown = struct { page: *const Page, alpha: f32 };

    /// Advances to time `now` (seconds); returns the page to draw.
    pub fn update(self: *Player, now: f32) ?Shown {
        if (self.pages.len == 0) return null;
        if (self.current == null and self.next_at == null) self.next_at = now + gap;
        if (self.next_at) |at| if (now >= at) {
            self.current = .{ .page = self.next, .start = now };
            self.next = (self.next + 1) % self.pages.len;
            self.next_at = null;
        };
        const cur = self.current orelse return null;
        const page = &self.pages[cur.page];
        const t = now - cur.start;
        // One second fading in, `hold` seconds shown, then fading out: the
        // game starts the fade at two thirds and reaches 0 after two
        // seconds; the page goes a second later.
        const out = t - (page.hold + 1);
        if (out > 3) {
            self.current = null;
            self.next_at = now + gap;
            return null;
        }
        const alpha = if (out > 0) @max((3 - out - 1) / 3, 0) else @min(t, 1);
        return .{ .page = page, .alpha = alpha };
    }

    /// Ends the page shown and starts the next one now (the Space key).
    pub fn advance(self: *Player, now: f32) void {
        self.current = null;
        self.next_at = now;
    }
};

test parse {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const src = "@colour=(1.0,0.5,0.25)\r\n@font=1\r\n@loc=(800.0,600.0)\r\n@hold=6.0\r\nAlpha\r\n\r\nBeta\r\n@cls\r\n@font=3\r\nGamma\r\n";
    const pages = try parse(arena.allocator(), src);
    try std.testing.expectEqual(2, pages.len);
    try std.testing.expectEqualStrings("Alpha\nBeta", pages[0].text);
    try std.testing.expectEqual(1, pages[0].font);
    try std.testing.expectEqual(0.5, pages[0].colour[1]);
    try std.testing.expectEqual(6, pages[0].hold);
    try std.testing.expectEqual(800, pages[0].loc[0]);
    try std.testing.expectEqualStrings("Gamma", pages[1].text);
    try std.testing.expectEqual(3, pages[1].font);
    try std.testing.expectEqual(6, pages[1].hold);
}

test Player {
    const pages = [_]Page{
        .{ .text = "a", .font = 2, .colour = .{ 1, 1, 1 }, .hold = 2, .loc = .{ 0, 0 } },
        .{ .text = "b", .font = 2, .colour = .{ 1, 1, 1 }, .hold = 2, .loc = .{ 0, 0 } },
    };
    var p: Player = .{ .pages = &pages };
    try std.testing.expectEqual(null, p.update(0));
    const first = p.update(3).?;
    try std.testing.expectEqualStrings("a", first.page.text);
    try std.testing.expectEqual(0, first.alpha);
    try std.testing.expectEqual(0.5, p.update(3.5).?.alpha);
    try std.testing.expectEqual(1, p.update(6).?.alpha);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 3.0), p.update(7).?.alpha, 1e-5);
    try std.testing.expectEqual(0, p.update(8.5).?.alpha);
    try std.testing.expectEqual(null, p.update(9.5)); // ended
    try std.testing.expectEqual(null, p.update(12));
    try std.testing.expectEqualStrings("b", p.update(12.5).?.page.text);
    p.advance(13);
    try std.testing.expectEqualStrings("a", p.update(13).?.page.text); // wraps
}
