//! ODF (object definition file) parser.
//!
//! ODFs define every ship, station, weapon and special weapon. They are
//! loosely structured text:
//!
//!     #include "craft.odf"          // textual include, resolved by name
//!     [GameObjectClass]             // optional section header (ignored)
//!     classLabel = "evolver"
//!     buildTime = 13.0;             // trailing ';' tolerated
//!     workerBeeHardpoints = "bot1" "bot2"
//!         "bot3" "bot4"             // values continue on following lines
//!     /* block comments */  # and bare '#' lines are comments too
//!
//! Keys are case-insensitive. When a key appears more than once (typically
//! an included default overridden further down) the last one wins. All ODFs
//! share one namespace: files are found by base name, whichever `odf/`
//! subfolder they live in.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Token = struct {
    pub const Kind = enum { string, bare };
    kind: Kind,
    text: []const u8,
};

pub const Entry = struct {
    /// Lowercased key.
    key: []const u8,
    /// Key as written, for diagnostics.
    key_raw: []const u8,
    tokens: []const Token,
    /// File the entry came from (base name) and its 1-based line.
    file: []const u8,
    line: u32,
    /// Include depth once expanded (0: the object's own file).
    depth: u8 = 0,
};

pub const Item = union(enum) {
    entry: Entry,
    include: struct { name: []const u8, line: u32 },
};

pub const Warning = struct {
    pub const Kind = enum {
        unterminated_string,
        unterminated_block_comment,
        value_without_key,
        malformed_include,
    };
    kind: Kind,
    line: u32,
};

/// One parsed file, with includes not yet expanded.
pub const File = struct {
    name: []const u8,
    items: []const Item,
    warnings: []const Warning,
};

/// Parses one file. Never fails on malformed input; problems become
/// warnings. Memory comes from `arena` and may reference `source`.
pub fn parse(arena: Allocator, name: []const u8, source: []const u8) Allocator.Error!File {
    const text = try stripComments(arena, source);

    var items: std.ArrayList(Item) = .empty;
    var warnings: std.ArrayList(Warning) = .empty;
    if (text.unterminated_block) try warnings.append(arena, .{ .kind = .unterminated_block_comment, .line = text.unterminated_block_line });

    var current: ?struct { index: usize, tokens: std.ArrayList(Token) } = null;
    var line_no: u32 = 0;
    var lines = std.mem.splitScalar(u8, text.cleaned, '\n');
    while (lines.next()) |raw| {
        line_no += 1;
        const line = std.mem.trim(u8, raw, " \t\r\x00");
        if (line.len == 0) continue;

        if (line[0] == '#') {
            if (std.mem.startsWith(u8, line, "#include")) {
                const toks = try tokenize(arena, line["#include".len..], line_no, &warnings);
                if (toks.len == 0) {
                    try warnings.append(arena, .{ .kind = .malformed_include, .line = line_no });
                } else {
                    try flush(arena, &items, &current);
                    try items.append(arena, .{ .include = .{ .name = toks[0].text, .line = line_no } });
                }
            }
            continue; // any other '#' line is a comment
        }
        if (line[0] == '[' and line[line.len - 1] == ']' and std.mem.indexOfScalar(u8, line, '=') == null) {
            continue; // section header, e.g. [GameObjectClass]
        }

        if (splitKey(line)) |kv| {
            try flush(arena, &items, &current);
            const key = try std.ascii.allocLowerString(arena, kv.key);
            try items.append(arena, .{ .entry = .{
                .key = key,
                .key_raw = kv.key,
                .tokens = &.{},
                .file = name,
                .line = line_no,
            } });
            current = .{ .index = items.items.len - 1, .tokens = .empty };
            const toks = try tokenize(arena, kv.value, line_no, &warnings);
            try current.?.tokens.appendSlice(arena, toks);
        } else {
            const toks = try tokenize(arena, line, line_no, &warnings);
            if (current) |*cur| {
                try cur.tokens.appendSlice(arena, toks);
            } else if (toks.len > 0) {
                try warnings.append(arena, .{ .kind = .value_without_key, .line = line_no });
            }
        }
    }
    try flush(arena, &items, &current);

    return .{ .name = name, .items = items.items, .warnings = warnings.items };
}

fn flush(arena: Allocator, items: *std.ArrayList(Item), current: anytype) Allocator.Error!void {
    if (current.*) |*cur| {
        items.items[cur.index].entry.tokens = try cur.tokens.toOwnedSlice(arena);
        current.* = null;
    }
}

const KeyValue = struct { key: []const u8, value: []const u8 };

/// `key = value` where key is an identifier (letters, digits, `_ . [ ]`).
fn splitKey(line: []const u8) ?KeyValue {
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return null;
    const key = std.mem.trim(u8, line[0..eq], " \t");
    if (key.len == 0) return null;
    if (!(std.ascii.isAlphabetic(key[0]) or key[0] == '_')) return null;
    for (key) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '[' or c == ']')) return null;
    }
    return .{ .key = key, .value = line[eq + 1 ..] };
}

fn isSeparator(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == ',' or c == ';' or c == 0;
}

fn tokenize(arena: Allocator, text: []const u8, line_no: u32, warnings: *std.ArrayList(Warning)) Allocator.Error![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (isSeparator(c)) {
            i += 1;
        } else if (c == '"') {
            const start = i + 1;
            if (std.mem.indexOfScalarPos(u8, text, start, '"')) |end| {
                try tokens.append(arena, .{ .kind = .string, .text = text[start..end] });
                i = end + 1;
            } else {
                // The game reads to end of line; so do we.
                try warnings.append(arena, .{ .kind = .unterminated_string, .line = line_no });
                const rest = std.mem.trimEnd(u8, text[start..], " \t\r;");
                try tokens.append(arena, .{ .kind = .string, .text = rest });
                i = text.len;
            }
        } else {
            const start = i;
            while (i < text.len and !isSeparator(text[i]) and text[i] != '"') i += 1;
            try tokens.append(arena, .{ .kind = .bare, .text = text[start..i] });
        }
    }
    return tokens.items;
}

const Stripped = struct {
    cleaned: []u8,
    unterminated_block: bool,
    unterminated_block_line: u32,
};

/// Copy of `source` with `//` and `/* */` comments blanked to spaces
/// (newlines kept, so line numbers survive). Quotes protect their content.
fn stripComments(arena: Allocator, source: []const u8) Allocator.Error!Stripped {
    const out = try arena.dupe(u8, source);
    var i: usize = 0;
    var line: u32 = 1;
    var in_string = false;
    var block_start_line: u32 = 0;
    var in_block = false;
    while (i < out.len) : (i += 1) {
        const c = out[i];
        if (c == '\n') {
            line += 1;
            in_string = false; // strings never span lines
            continue;
        }
        if (in_block) {
            if (c == '*' and i + 1 < out.len and out[i + 1] == '/') {
                out[i] = ' ';
                out[i + 1] = ' ';
                i += 1;
                in_block = false;
            } else {
                out[i] = ' ';
            }
            continue;
        }
        if (in_string) {
            if (c == '"') in_string = false;
            continue;
        }
        if (c == '"') {
            in_string = true;
        } else if (c == '/' and i + 1 < out.len and out[i + 1] == '/') {
            while (i < out.len and out[i] != '\n') : (i += 1) out[i] = ' ';
            i -%= 1; // let the loop see the newline
        } else if (c == '/' and i + 1 < out.len and out[i + 1] == '*') {
            out[i] = ' ';
            out[i + 1] = ' ';
            i += 1;
            in_block = true;
            block_start_line = line;
        }
    }
    return .{ .cleaned = out, .unterminated_block = in_block, .unterminated_block_line = block_start_line };
}

/// An object with includes expanded: what the engine sees for one ODF.
pub const Object = struct {
    name: []const u8,
    /// All entries in definition order, includes inlined.
    entries: []const Entry,
    /// Lowercased key -> index of its last definition in `entries`.
    index: std.StringHashMapUnmanaged(u32),

    pub fn get(self: *const Object, key: []const u8) ?*const Entry {
        var buf: [128]u8 = undefined;
        if (key.len > buf.len) return null;
        const lower = std.ascii.lowerString(buf[0..key.len], key);
        const i = self.index.get(lower) orelse return null;
        return &self.entries[i];
    }

    /// The tokens of `key` as the interface layout reads them: the
    /// outermost file's definition wins over an included file's (gui_
    /// interface.cfg's minimap filter areas over gui_glob16x12.cfg's), and
    /// within one file the first definition wins (gui_glob16x12.cfg
    /// defines infoSingleDilithiumBarArea twice; ShipDisplay uses the
    /// first).
    pub fn getFirstList(self: *const Object, key: []const u8) []const Token {
        if (self.get(key) == null) return &.{};
        var best: ?*const Entry = null;
        for (self.entries) |*e| if (std.ascii.eqlIgnoreCase(e.key, key)) {
            if (best == null or e.depth < best.?.depth) best = e;
        };
        return if (best) |b| b.tokens else &.{};
    }

    pub fn has(self: *const Object, key: []const u8) bool {
        return self.get(key) != null;
    }

    /// First token as text (quoted or not).
    pub fn getString(self: *const Object, key: []const u8) ?[]const u8 {
        const e = self.get(key) orelse return null;
        if (e.tokens.len == 0) return null;
        return e.tokens[0].text;
    }

    pub fn getFloat(self: *const Object, key: []const u8) ?f32 {
        const s = self.getString(key) orelse return null;
        return parseFloat(s);
    }

    pub fn getInt(self: *const Object, key: []const u8) ?i32 {
        const s = self.getString(key) orelse return null;
        return parseInt(s);
    }

    pub fn getBool(self: *const Object, key: []const u8) ?bool {
        const v = self.getInt(key) orelse return null;
        return v != 0;
    }

    /// All tokens as text, e.g. a hardpoint list.
    pub fn getList(self: *const Object, key: []const u8) []const Token {
        const e = self.get(key) orelse return &.{};
        return e.tokens;
    }
};

/// Numbers as the game writes them: "13.0", ".5", "-2", "1.0f", "1e-3".
pub fn parseFloat(text: []const u8) ?f32 {
    var s = std.mem.trim(u8, text, " \t;");
    if (s.len > 1 and (s[s.len - 1] == 'f' or s[s.len - 1] == 'F')) s = s[0 .. s.len - 1];
    return std.fmt.parseFloat(f32, s) catch null;
}

/// Integers; accepts float spellings ("1.0") by truncating, like atoi.
pub fn parseInt(text: []const u8) ?i32 {
    const s = std.mem.trim(u8, text, " \t;");
    if (std.fmt.parseInt(i32, s, 0)) |v| return v else |_| {}
    const f = parseFloat(s) orelse return null;
    if (!std.math.isFinite(f) or @abs(f) > 2147483647.0) return null;
    return @intFromFloat(f);
}

/// Every ODF in an install, by lowercased base name.
pub const Database = struct {
    arena_state: std.heap.ArenaAllocator,
    files: std.StringArrayHashMapUnmanaged(File),
    /// Folder each file was found in, relative to `odf/` ("ships", ...).
    folders: std.StringArrayHashMapUnmanaged([]const u8),

    pub const ResolveError = error{ NotFound, IncludeCycle, IncludeTooDeep } || Allocator.Error;

    pub fn init(gpa: Allocator) Database {
        return .{ .arena_state = .init(gpa), .files = .empty, .folders = .empty };
    }

    pub fn deinit(self: *Database) void {
        self.arena_state.deinit();
        self.* = undefined;
    }

    pub fn arena(self: *Database) Allocator {
        return self.arena_state.allocator();
    }

    /// Adds one file's source. `folder` is informational.
    pub fn add(self: *Database, name: []const u8, folder: []const u8, source: []const u8) !void {
        const a = self.arena();
        const key = try std.ascii.allocLowerString(a, name);
        const owned_source = try a.dupe(u8, source);
        const file = try parse(a, try a.dupe(u8, name), owned_source);
        try self.files.put(a, key, file);
        try self.folders.put(a, key, try a.dupe(u8, folder));
    }

    /// Loads every `*.odf` under `odf_dir`, recursively.
    pub fn loadDir(self: *Database, io: Io, odf_dir: Io.Dir) !void {
        var walker = try odf_dir.walk(self.arena());
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.ascii.endsWithIgnoreCase(entry.basename, ".odf")) continue;
            const source = try entry.dir.readFileAlloc(io, entry.basename, self.arena(), .limited(16 * 1024 * 1024));
            const folder = std.fs.path.dirname(entry.path) orelse "";
            try self.add(entry.basename, folder, source);
        }
    }

    pub fn getFile(self: *const Database, name: []const u8) ?*const File {
        var buf: [256]u8 = undefined;
        if (name.len > buf.len) return null;
        return self.files.getPtr(std.ascii.lowerString(buf[0..name.len], name));
    }

    /// Expands includes and builds the key index for one ODF. `name` may
    /// omit the ".odf" extension.
    pub fn resolve(self: *Database, gpa: Allocator, name: []const u8) ResolveError!Object {
        var entries: std.ArrayList(Entry) = .empty;
        errdefer entries.deinit(gpa);
        var stack: [16][]const u8 = undefined;
        try self.expand(gpa, name, &entries, &stack, 0);

        var index: std.StringHashMapUnmanaged(u32) = .empty;
        errdefer index.deinit(gpa);
        for (entries.items, 0..) |e, i| try index.put(gpa, e.key, @intCast(i));
        return .{ .name = name, .entries = try entries.toOwnedSlice(gpa), .index = index };
    }

    fn expand(
        self: *Database,
        gpa: Allocator,
        name: []const u8,
        out: *std.ArrayList(Entry),
        stack: *[16][]const u8,
        depth: usize,
    ) ResolveError!void {
        if (depth == stack.len) return error.IncludeTooDeep;
        const file = self.getFile(name) orelse blk: {
            var buf: [256]u8 = undefined;
            const with_ext = std.fmt.bufPrint(&buf, "{s}.odf", .{name}) catch return error.NotFound;
            break :blk self.getFile(with_ext) orelse return error.NotFound;
        };
        for (stack[0..depth]) |open| {
            if (std.ascii.eqlIgnoreCase(open, file.name)) return error.IncludeCycle;
        }
        stack[depth] = file.name;
        for (file.items) |item| switch (item) {
            .entry => |e| {
                var copy = e;
                copy.depth = @intCast(@min(depth, 255));
                try out.append(gpa, copy);
            },
            .include => |inc| try self.expand(gpa, inc.name, out, stack, depth + 1),
        };
    }
};

pub fn deinitObject(obj: *Object, gpa: Allocator) void {
    gpa.free(obj.entries);
    obj.index.deinit(gpa);
    obj.* = undefined;
}

const testing = std.testing;

test "basic entries, comments and value shapes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const src =
        "#include \"craft.odf\"\r\n" ++
        "# a comment line\r\n" ++
        "##########\r\n" ++
        "[GameObjectClass]\r\n" ++
        "classLabel = \"evolver\" // trailing comment\r\n" ++
        "buildTime = 13.0;\r\n" ++
        "range = .5\r\n" ++
        "/* block\r\n comment = 1 */ maxHealth = 100\r\n" ++
        "workerBeeHardpoints = \"bot1\" \"bot2\"\r\n" ++
        "    \"bot3\" \"bot4\"\r\n" ++
        "url = \"http://x//y\"\r\n" ++
        "empty =\r\n";
    const f = try parse(arena_state.allocator(), "test.odf", src);
    try testing.expectEqual(@as(usize, 0), f.warnings.len);
    try testing.expectEqualStrings("craft.odf", f.items[0].include.name);
    try testing.expectEqualStrings("classlabel", f.items[1].entry.key);
    try testing.expectEqualStrings("evolver", f.items[1].entry.tokens[0].text);
    try testing.expectEqual(Token.Kind.string, f.items[1].entry.tokens[0].kind);
    try testing.expectEqualStrings("13.0", f.items[2].entry.tokens[0].text);
    try testing.expectEqualStrings(".5", f.items[3].entry.tokens[0].text);
    try testing.expectEqualStrings("maxhealth", f.items[4].entry.key);
    try testing.expectEqual(@as(u32, 9), f.items[4].entry.line);
    try testing.expectEqual(@as(usize, 4), f.items[5].entry.tokens.len);
    try testing.expectEqualStrings("http://x//y", f.items[6].entry.tokens[0].text);
    try testing.expectEqual(@as(usize, 0), f.items[7].entry.tokens.len);
}

test "sloppy input becomes warnings, not errors" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const f = try parse(arena_state.allocator(), "x.odf", "\"orphan\"\nhotkey = \"HOTKEY_F\nvalue = 1,2,3\n/* never closed");
    try testing.expectEqual(@as(usize, 3), f.warnings.len);
    try testing.expectEqualStrings("HOTKEY_F", f.items[0].entry.tokens[0].text);
    try testing.expectEqual(@as(usize, 3), f.items[1].entry.tokens.len);
}

test "includes resolve, later keys win, case-insensitive" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try db.add("craft.odf", "ships", "maxHealth = 100\nmaxSpeed = 10\n");
    try db.add("Const.odf", "ships", "#include \"craft.odf\"\ncanAttack = 0\n");
    try db.add("fconst.odf", "ships", "#include \"const.odf\"\nMAXHEALTH = 250\nbuildTime = 13.0f\n");
    try db.add("loop.odf", "ships", "#include \"loop.odf\"\n");

    var obj = try db.resolve(testing.allocator, "FCONST");
    defer deinitObject(&obj, testing.allocator);
    try testing.expectEqual(@as(?i32, 250), obj.getInt("maxHealth"));
    try testing.expectEqual(@as(?i32, 10), obj.getInt("maxspeed"));
    try testing.expectEqual(@as(?bool, false), obj.getBool("canAttack"));
    try testing.expectEqual(@as(?f32, 13.0), obj.getFloat("buildTime"));
    try testing.expectEqualStrings("fconst.odf", obj.get("maxhealth").?.file);

    try testing.expectError(error.IncludeCycle, db.resolve(testing.allocator, "loop"));
    try testing.expectError(error.NotFound, db.resolve(testing.allocator, "nope"));
}

test "number parsing" {
    try testing.expectEqual(@as(?f32, 0.5), parseFloat(".5"));
    try testing.expectEqual(@as(?f32, 1.0), parseFloat("1.0f"));
    try testing.expectEqual(@as(?i32, 1), parseInt("1.0"));
    try testing.expectEqual(@as(?i32, 16), parseInt("0x10"));
    try testing.expectEqual(@as(?i32, null), parseInt("abc"));
}

test "layout lookups: the including file wins, then the first in a file" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try db.add("glob.cfg", "misc", "areaA = 1 1 169 22\nbar = 1\nbar = 2\n");
    try db.add("iface.cfg", "misc", "#include \"glob.cfg\"\nareaA = 2 2 50 20\n");
    try db.add("race.cfg", "misc", "#include \"iface.cfg\"\n");
    var obj = try db.resolve(testing.allocator, "race.cfg");
    defer deinitObject(&obj, testing.allocator);
    try testing.expectEqualStrings("50", obj.getFirstList("areaA")[2].text);
    try testing.expectEqualStrings("1", obj.getFirstList("bar")[0].text);
}
