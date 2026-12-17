//! Brace-block text files: `Input.map` (key bindings), `label.map` (UI
//! strings) and `events.dat` (event sounds and messages). One family:
//!
//!     # comment
//!     left_click {                     // Input.map
//!         + mouse LeftBtn
//!     }
//!     multiplayer_connection {         // label.map: {text} is one token
//!         + title {MULTIPLAYER CONNECTION}
//!     }
//!     CannotRepair{                    // events.dat
//!     Table
//!         Sound <borg> "gvobcv77.wav"
//!     Text "EVENTS_NO_REPAIR_FACILITIES"
//!     }
//!
//! The parser keeps every line's tokens; meaning is assigned by the
//! consumer (input system, string table, event system).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Token = struct {
    pub const Kind = enum {
        word,
        /// "quoted"
        quoted,
        /// <tag>
        tag,
        /// {free text}
        text,
    };
    kind: Kind,
    /// Without the surrounding quotes/brackets.
    text: []const u8,
};

pub const Line = struct {
    tokens: []const Token,
    line: u32,
};

pub const Block = struct {
    name: []const u8,
    lines: []const Line,
    line: u32,

    /// For `+ key value...` lines (Input.map, label.map): the tokens after
    /// the key, or null.
    pub fn entry(self: *const Block, key: []const u8) ?[]const Token {
        for (self.lines) |l| {
            const t = l.tokens;
            if (t.len >= 2 and std.mem.eql(u8, t[0].text, "+") and std.ascii.eqlIgnoreCase(t[1].text, key)) return t[2..];
        }
        return null;
    }
};

pub const Warning = struct {
    pub const Kind = enum { unterminated_block, unexpected_close, content_outside_block, unterminated_token };
    kind: Kind,
    line: u32,
};

pub const BlockFile = struct {
    blocks: []const Block,
    warnings: []const Warning,

    pub fn find(self: *const BlockFile, name: []const u8) ?*const Block {
        for (self.blocks) |*b| if (std.ascii.eqlIgnoreCase(b.name, name)) return b;
        return null;
    }
};

pub fn parse(arena: Allocator, source: []const u8) Allocator.Error!BlockFile {
    var blocks: std.ArrayList(Block) = .empty;
    var warnings: std.ArrayList(Warning) = .empty;
    var current: ?struct { name: []const u8, line: u32, lines: std.ArrayList(Line) } = null;

    var line_no: u32 = 0;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |raw| {
        line_no += 1;
        var opens = false;
        const toks = try tokenizeLine(arena, raw, &opens, &warnings, line_no);

        if (toks.len == 1 and toks[0].kind == .word and std.mem.eql(u8, toks[0].text, "}")) {
            if (current) |*c| {
                try blocks.append(arena, .{ .name = c.name, .lines = c.lines.items, .line = c.line });
                current = null;
            } else try warnings.append(arena, .{ .kind = .unexpected_close, .line = line_no });
            continue;
        }
        if (opens) {
            if (current) |*c| {
                // Unclosed block followed by a new one: close it.
                try warnings.append(arena, .{ .kind = .unterminated_block, .line = c.line });
                try blocks.append(arena, .{ .name = c.name, .lines = c.lines.items, .line = c.line });
            }
            current = .{ .name = if (toks.len > 0) toks[0].text else "", .line = line_no, .lines = .empty };
            continue;
        }
        if (toks.len == 0) continue;
        if (current) |*c| {
            try c.lines.append(arena, .{ .tokens = toks, .line = line_no });
        } else {
            try warnings.append(arena, .{ .kind = .content_outside_block, .line = line_no });
        }
    }
    if (current) |*c| {
        try warnings.append(arena, .{ .kind = .unterminated_block, .line = c.line });
        try blocks.append(arena, .{ .name = c.name, .lines = c.lines.items, .line = c.line });
    }
    return .{ .blocks = blocks.items, .warnings = warnings.items };
}

/// Tokens of one line; sets `opens` if the line ends with an unmatched `{`.
fn tokenizeLine(
    arena: Allocator,
    raw: []const u8,
    opens: *bool,
    warnings: *std.ArrayList(Warning),
    line_no: u32,
) Allocator.Error![]const Token {
    var toks: std.ArrayList(Token) = .empty;
    const line = std.mem.trimEnd(u8, raw, "\r");
    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        switch (c) {
            ' ', '\t' => i += 1,
            '#' => break,
            '"', '<' => {
                const close: u8 = if (c == '"') '"' else '>';
                const end = std.mem.indexOfScalarPos(u8, line, i + 1, close) orelse {
                    try warnings.append(arena, .{ .kind = .unterminated_token, .line = line_no });
                    // Shipped data has a few of these; read to end of line.
                    const rest = std.mem.trimEnd(u8, line[i + 1 ..], " \t\"");
                    try toks.append(arena, .{ .kind = if (c == '"') .quoted else .tag, .text = rest });
                    break;
                };
                try toks.append(arena, .{ .kind = if (c == '"') .quoted else .tag, .text = line[i + 1 .. end] });
                i = end + 1;
            },
            '{' => {
                if (std.mem.indexOfScalarPos(u8, line, i + 1, '}')) |end| {
                    try toks.append(arena, .{ .kind = .text, .text = line[i + 1 .. end] });
                    i = end + 1;
                } else {
                    opens.* = true;
                    break;
                }
            },
            '}' => {
                try toks.append(arena, .{ .kind = .word, .text = "}" });
                i += 1;
            },
            else => {
                const start = i;
                while (i < line.len and std.mem.indexOfScalar(u8, " \t#\"<{}", line[i]) == null) i += 1;
                try toks.append(arena, .{ .kind = .word, .text = line[start..i] });
            },
        }
    }
    return toks.items;
}

const testing = std.testing;

test "input map, labels and events" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const src =
        "# Control Key\r\n" ++
        "control {\r\n" ++
        "\t+ keyboard\tControl\r\n" ++
        "}\r\n" ++
        "multiplayer_connection {\r\n" ++
        "\t+ title\t\t\t{MULTIPLAYER CONNECTION}\r\n" ++
        "}\r\n" ++
        "InvalidEvent { #this event should be the first in this file\r\n" ++
        "}\r\n" ++
        "CannotRepair{\r\n" ++
        "Table\r\n" ++
        "\tSound <borg> \"gvobcv77.wav\"\r\n" ++
        "Text \"EVENTS_NO_REPAIR_FACILITIES\"\r\n" ++
        "}\r\n";
    const f = try parse(arena_state.allocator(), src);
    try testing.expectEqual(@as(usize, 0), f.warnings.len);
    try testing.expectEqual(@as(usize, 4), f.blocks.len);
    try testing.expectEqualStrings("Control", f.find("control").?.entry("keyboard").?[0].text);
    const title = f.find("multiplayer_connection").?.entry("title").?[0];
    try testing.expectEqual(Token.Kind.text, title.kind);
    try testing.expectEqualStrings("MULTIPLAYER CONNECTION", title.text);
    try testing.expectEqual(@as(usize, 0), f.find("InvalidEvent").?.lines.len);
    const sound = f.find("cannotrepair").?.lines[1].tokens;
    try testing.expectEqual(Token.Kind.tag, sound[1].kind);
    try testing.expectEqualStrings("gvobcv77.wav", sound[2].text);
}

test "warnings" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const f = try parse(arena_state.allocator(), "stray\n}\na {\n Sound \"fedev_lat_trans.wav\t\t\n");
    try testing.expectEqual(@as(usize, 4), f.warnings.len);
    try testing.expectEqualStrings("fedev_lat_trans.wav", f.blocks[0].lines[0].tokens[1].text);
}
