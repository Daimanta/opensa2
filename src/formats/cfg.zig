//! Parser and evaluator for the engine's `*_CFG.h` configuration files.
//!
//! These look like C headers and the original engine interprets them at
//! startup (`IParser`/`Expression` in armada2.map). The dialect:
//!
//!     #include "ART_CFG.h"
//!     #define cfgINTRO_MOVIE_NAME "Intro.bik"
//!     float cfgDEFEND_TIME = 60.0 * 60.0;          // expressions
//!     float SCALE = STAR_FAR_CLIP_PLANE*0.02;      // refer to earlier names
//!     char MISSIONS_DIRECTORY[256] = ".\missions"; // no escape sequences
//!     struct MP_Resource_Class { char key[32]; int dilithium; };
//!     MP_Resource_Class TABLE[MODES] = { "sr_normal", 3500, ... };
//!
//! Initialiser lists are stored flat (C brace elision); `Config.rows`
//! regroups them by the struct's field count. Strings may span lines.
//! Problems become warnings: the game tolerates e.g. a missing include.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Value = union(enum) {
    int: i64,
    float: f64,
    string: []const u8,
    list: []const Value,

    pub fn asFloat(v: Value) ?f64 {
        return switch (v) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
            else => null,
        };
    }

    pub fn asInt(v: Value) ?i64 {
        return switch (v) {
            .int => |i| i,
            .float => |f| if (std.math.isFinite(f) and @abs(f) < 9.2e18) @intFromFloat(f) else null,
            else => null,
        };
    }

    pub fn asString(v: Value) ?[]const u8 {
        return switch (v) {
            .string => |s| s,
            else => null,
        };
    }
};

pub const Decl = struct {
    name: []const u8,
    /// "int", "float", "char", a struct name, or "#define".
    type_name: []const u8,
    value: Value,
    file: []const u8,
    line: u32,
};

pub const Field = struct {
    name: []const u8,
    type_name: []const u8,
};

pub const Warning = struct {
    pub const Kind = enum {
        missing_include,
        include_too_deep,
        unknown_identifier,
        syntax_error,
        unterminated_string,
        unterminated_comment,
    };
    kind: Kind,
    file: []const u8,
    line: u32,
    /// Identifier or token involved, when there is one.
    detail: []const u8 = "",
};

/// Supplies the source of an included file, or null if it does not exist.
pub const IncludeResolver = struct {
    context: *anyopaque,
    read: *const fn (context: *anyopaque, name: []const u8) ?[]const u8,
};

pub const Config = struct {
    decls: std.StringArrayHashMapUnmanaged(Decl) = .empty,
    structs: std.StringHashMapUnmanaged([]const Field) = .empty,
    warnings: std.ArrayList(Warning) = .empty,

    pub fn get(self: *const Config, name: []const u8) ?Value {
        const d = self.decls.get(name) orelse return null;
        return d.value;
    }

    pub fn getFloat(self: *const Config, name: []const u8) ?f64 {
        return (self.get(name) orelse return null).asFloat();
    }

    pub fn getInt(self: *const Config, name: []const u8) ?i64 {
        return (self.get(name) orelse return null).asInt();
    }

    pub fn getString(self: *const Config, name: []const u8) ?[]const u8 {
        return (self.get(name) orelse return null).asString();
    }

    /// Rows of a struct-typed array, each `fields.len` values long. A
    /// trailing partial row (the game allows short initialisers) is
    /// returned as-is.
    pub fn rows(self: *const Config, name: []const u8) ?RowIterator {
        const d = self.decls.get(name) orelse return null;
        const fields = self.structs.get(d.type_name) orelse return null;
        const list = switch (d.value) {
            .list => |l| l,
            else => return null,
        };
        return .{ .values = list, .width = fields.len };
    }
};

pub const RowIterator = struct {
    values: []const Value,
    width: usize,
    pos: usize = 0,

    pub fn next(it: *RowIterator) ?[]const Value {
        if (it.pos >= it.values.len or it.width == 0) return null;
        const end = @min(it.pos + it.width, it.values.len);
        defer it.pos = end;
        return it.values[it.pos..end];
    }
};

/// Parses `source` (named `name`) and everything it includes into `config`.
/// Later files can refer to names declared earlier, so call this in the
/// order the engine loads them (RTS_CFG.h first: it includes the others).
pub fn parse(
    arena: Allocator,
    config: *Config,
    name: []const u8,
    source: []const u8,
    resolver: ?IncludeResolver,
) Allocator.Error!void {
    var p: Parser = .{ .arena = arena, .config = config, .resolver = resolver };
    try p.parseFile(name, source, 0);
}

const max_include_depth = 8;

const Tok = struct {
    const Kind = enum { ident, number, string, char, punct, directive, eof };
    kind: Kind,
    text: []const u8,
    line: u32,
};

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    at_line_start: bool = true,
    unterminated_string: bool = false,
    unterminated_comment: bool = false,

    fn next(lx: *Lexer) Tok {
        while (lx.pos < lx.src.len) {
            const c = lx.src[lx.pos];
            if (c == '\n') {
                lx.line += 1;
                lx.pos += 1;
                lx.at_line_start = true;
            } else if (c == ' ' or c == '\t' or c == '\r' or c == 0x0c or c == 0) {
                lx.pos += 1;
            } else if (c == '/' and lx.peekAt(1) == '/') {
                while (lx.pos < lx.src.len and lx.src[lx.pos] != '\n') lx.pos += 1;
            } else if (c == '/' and lx.peekAt(1) == '*') {
                lx.pos += 2;
                while (true) {
                    if (lx.pos + 1 >= lx.src.len) {
                        lx.pos = lx.src.len;
                        lx.unterminated_comment = true;
                        break;
                    }
                    if (lx.src[lx.pos] == '\n') lx.line += 1;
                    if (lx.src[lx.pos] == '*' and lx.src[lx.pos + 1] == '/') {
                        lx.pos += 2;
                        break;
                    }
                    lx.pos += 1;
                }
            } else break;
        }
        if (lx.pos >= lx.src.len) return .{ .kind = .eof, .text = "", .line = lx.line };

        const start = lx.pos;
        const line = lx.line;
        const c = lx.src[lx.pos];
        const line_start = lx.at_line_start;
        lx.at_line_start = false;

        if (c == '#' and line_start) {
            while (lx.pos < lx.src.len and lx.src[lx.pos] != '\n') lx.pos += 1;
            return .{ .kind = .directive, .text = std.mem.trimEnd(u8, lx.src[start + 1 .. lx.pos], " \t\r"), .line = line };
        }
        if (c == '"') {
            lx.pos += 1;
            const s = lx.pos;
            while (lx.pos < lx.src.len and lx.src[lx.pos] != '"') {
                if (lx.src[lx.pos] == '\n') lx.line += 1;
                lx.pos += 1;
            }
            if (lx.pos >= lx.src.len) {
                lx.unterminated_string = true;
                return .{ .kind = .string, .text = lx.src[s..], .line = line };
            }
            lx.pos += 1;
            return .{ .kind = .string, .text = lx.src[s .. lx.pos - 1], .line = line };
        }
        if (c == '\'') {
            // Character literal: 'S', '\0', '\''.
            const s = lx.pos + 1;
            var end = s;
            if (end < lx.src.len and lx.src[end] == '\\') end += 1;
            end += 1;
            if (end < lx.src.len and lx.src[end] == '\'') {
                lx.pos = end + 1;
                return .{ .kind = .char, .text = lx.src[s..end], .line = line };
            }
        }
        if (std.ascii.isAlphabetic(c) or c == '_') {
            while (lx.pos < lx.src.len and (std.ascii.isAlphanumeric(lx.src[lx.pos]) or lx.src[lx.pos] == '_')) lx.pos += 1;
            return .{ .kind = .ident, .text = lx.src[start..lx.pos], .line = line };
        }
        if (std.ascii.isDigit(c) or (c == '.' and lx.peekAt(1) != null and std.ascii.isDigit(lx.peekAt(1).?))) {
            while (lx.pos < lx.src.len) {
                const d = lx.src[lx.pos];
                if (std.ascii.isAlphanumeric(d) or d == '.') {
                    lx.pos += 1;
                } else if ((d == '-' or d == '+') and (lx.src[lx.pos - 1] == 'e' or lx.src[lx.pos - 1] == 'E') and
                    !std.mem.startsWith(u8, lx.src[start..], "0x"))
                {
                    lx.pos += 1;
                } else break;
            }
            return .{ .kind = .number, .text = lx.src[start..lx.pos], .line = line };
        }
        lx.pos += 1;
        return .{ .kind = .punct, .text = lx.src[start..lx.pos], .line = line };
    }

    fn peekAt(lx: *const Lexer, offset: usize) ?u8 {
        return if (lx.pos + offset < lx.src.len) lx.src[lx.pos + offset] else null;
    }
};

const Parser = struct {
    arena: Allocator,
    config: *Config,
    resolver: ?IncludeResolver,

    // Per-file state.
    lx: Lexer = undefined,
    tok: Tok = undefined,
    file: []const u8 = "",

    const Error = error{ OutOfMemory, Syntax };

    fn parseFile(p: *Parser, name: []const u8, source: []const u8, depth: usize) Allocator.Error!void {
        const saved_lx = p.lx;
        const saved_tok = p.tok;
        const saved_file = p.file;
        defer {
            p.lx = saved_lx;
            p.tok = saved_tok;
            p.file = saved_file;
        }
        p.lx = .{ .src = source };
        p.file = name;
        p.advance();

        while (p.tok.kind != .eof) {
            if (p.tok.kind == .directive) {
                const dir_tok = p.tok;
                p.advance();
                try p.directive(dir_tok, depth);
                continue;
            }
            p.statement() catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Syntax => {
                    try p.warn(.syntax_error, p.tok.line, p.tok.text);
                    p.recover();
                },
            };
        }
        if (p.lx.unterminated_string) try p.warn(.unterminated_string, p.lx.line, "");
        if (p.lx.unterminated_comment) try p.warn(.unterminated_comment, p.lx.line, "");
    }

    fn advance(p: *Parser) void {
        p.tok = p.lx.next();
    }

    fn isPunct(p: *const Parser, s: []const u8) bool {
        return p.tok.kind == .punct and std.mem.eql(u8, p.tok.text, s);
    }

    fn expectPunct(p: *Parser, s: []const u8) Error!void {
        if (!p.isPunct(s)) return error.Syntax;
        p.advance();
    }

    fn expectIdent(p: *Parser) Error![]const u8 {
        if (p.tok.kind != .ident) return error.Syntax;
        defer p.advance();
        return p.tok.text;
    }

    fn warn(p: *Parser, kind: Warning.Kind, line: u32, detail: []const u8) Allocator.Error!void {
        try p.config.warnings.append(p.arena, .{ .kind = kind, .file = p.file, .line = line, .detail = detail });
    }

    /// Skips to just past the next top-level ';'.
    fn recover(p: *Parser) void {
        var depth: usize = 0;
        while (p.tok.kind != .eof) {
            if (p.tok.kind == .directive and depth == 0) return;
            if (p.isPunct("{")) depth += 1;
            if (p.isPunct("}") and depth > 0) depth -= 1;
            if (p.isPunct(";") and depth == 0) {
                p.advance();
                return;
            }
            p.advance();
        }
    }

    fn directive(p: *Parser, tok: Tok, depth: usize) Allocator.Error!void {
        var it = std.mem.tokenizeAny(u8, tok.text, " \t");
        const word = it.next() orelse return;
        const rest = std.mem.trim(u8, it.rest(), " \t");
        if (std.mem.eql(u8, word, "include")) {
            const inc_name = std.mem.trim(u8, rest, "\"<> \t");
            if (depth >= max_include_depth) return p.warn(.include_too_deep, tok.line, inc_name);
            const resolver = p.resolver orelse return p.warn(.missing_include, tok.line, inc_name);
            const source = resolver.read(resolver.context, inc_name) orelse
                return p.warn(.missing_include, tok.line, inc_name);
            return p.parseFile(inc_name, source, depth + 1);
        }
        if (std.mem.eql(u8, word, "define")) {
            var parts = std.mem.tokenizeAny(u8, rest, " \t");
            const name = parts.next() orelse return p.warn(.syntax_error, tok.line, "#define");
            const body = std.mem.trim(u8, parts.rest(), " \t");
            var value: Value = .{ .int = 1 };
            if (body.len > 0) {
                // Evaluate the body as an expression with a sub-lexer.
                const saved_lx = p.lx;
                const saved_tok = p.tok;
                p.lx = .{ .src = body, .line = tok.line };
                p.advance();
                value = p.expression() catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Syntax => .{ .string = body },
                };
                p.lx = saved_lx;
                p.tok = saved_tok;
            }
            return p.declare(name, "#define", value, tok.line);
        }
        // #ifdef, #pragma, ...: not used by the shipped files; ignore.
    }

    fn declare(p: *Parser, name: []const u8, type_name: []const u8, value: Value, line: u32) Allocator.Error!void {
        try p.config.decls.put(p.arena, name, .{ .name = name, .type_name = type_name, .value = value, .file = p.file, .line = line });
    }

    fn statement(p: *Parser) Error!void {
        if (p.isPunct(";")) return p.advance();
        if (p.tok.kind == .ident and std.mem.eql(u8, p.tok.text, "struct")) return p.structDef();

        const line = p.tok.line;
        var type_name = try p.expectIdent();
        // Qualifiers: const, unsigned, static ...
        while (isQualifier(type_name)) type_name = try p.expectIdent();
        while (p.isPunct("*")) p.advance();
        const name = try p.expectIdent();

        var is_array = false;
        while (p.isPunct("[")) {
            p.advance();
            is_array = true;
            if (!p.isPunct("]")) _ = try p.expression();
            try p.expectPunct("]");
        }

        var value: Value = if (isFloatType(type_name)) .{ .float = 0 } else .{ .int = 0 };
        if (is_array and !std.mem.eql(u8, type_name, "char")) value = .{ .list = &.{} };
        if (std.mem.eql(u8, type_name, "char") and is_array) value = .{ .string = "" };

        if (p.isPunct("=")) {
            p.advance();
            if (p.isPunct("{")) {
                var list: std.ArrayList(Value) = .empty;
                try p.initList(&list);
                value = .{ .list = list.items };
            } else {
                value = coerce(type_name, try p.expression());
            }
        }
        try p.expectPunct(";");
        try p.declare(name, type_name, value, line);
    }

    fn structDef(p: *Parser) Error!void {
        p.advance(); // struct
        const name = try p.expectIdent();
        try p.expectPunct("{");
        var fields: std.ArrayList(Field) = .empty;
        while (!p.isPunct("}")) {
            if (p.tok.kind == .eof) return error.Syntax;
            var type_name = try p.expectIdent();
            while (isQualifier(type_name)) type_name = try p.expectIdent();
            while (p.isPunct("*")) p.advance();
            const field = try p.expectIdent();
            while (p.isPunct("[")) {
                p.advance();
                if (!p.isPunct("]")) _ = try p.expression();
                try p.expectPunct("]");
            }
            try p.expectPunct(";");
            try fields.append(p.arena, .{ .name = field, .type_name = type_name });
        }
        p.advance(); // }
        try p.expectPunct(";");
        try p.config.structs.put(p.arena, name, fields.items);
    }

    /// `{ a, b, { c, d }, }` flattened into `out`.
    fn initList(p: *Parser, out: *std.ArrayList(Value)) Error!void {
        try p.expectPunct("{");
        while (!p.isPunct("}")) {
            if (p.tok.kind == .eof) return error.Syntax;
            if (p.isPunct("{")) {
                try p.initList(out);
            } else {
                try out.append(p.arena, try p.expression());
            }
            if (p.isPunct(",")) p.advance() else if (!p.isPunct("}")) return error.Syntax;
        }
        p.advance();
    }

    fn expression(p: *Parser) Error!Value {
        var left = try p.term();
        while (p.isPunct("+") or p.isPunct("-")) {
            const op = p.tok.text[0];
            p.advance();
            left = try arith(op, left, try p.term());
        }
        return left;
    }

    fn term(p: *Parser) Error!Value {
        var left = try p.unary();
        while (p.isPunct("*") or p.isPunct("/")) {
            const op = p.tok.text[0];
            p.advance();
            left = try arith(op, left, try p.unary());
        }
        return left;
    }

    fn unary(p: *Parser) Error!Value {
        if (p.isPunct("-")) {
            p.advance();
            return arith('-', .{ .int = 0 }, try p.unary());
        }
        if (p.isPunct("+")) {
            p.advance();
            return p.unary();
        }
        return p.primary();
    }

    fn primary(p: *Parser) Error!Value {
        const tok = p.tok;
        switch (tok.kind) {
            .number => {
                p.advance();
                return parseNumber(tok.text) orelse error.Syntax;
            },
            .string => {
                p.advance();
                // Adjacent literals concatenate, as in C.
                if (p.tok.kind != .string) return .{ .string = tok.text };
                var buf: std.ArrayList(u8) = .empty;
                try buf.appendSlice(p.arena, tok.text);
                while (p.tok.kind == .string) : (p.advance()) try buf.appendSlice(p.arena, p.tok.text);
                return .{ .string = buf.items };
            },
            .char => {
                p.advance();
                const ch: u8 = if (tok.text.len == 2) switch (tok.text[1]) {
                    'n' => '\n',
                    't' => '\t',
                    '0' => 0,
                    else => tok.text[1],
                } else tok.text[0];
                return .{ .int = ch };
            },
            .ident => {
                p.advance();
                if (std.mem.eql(u8, tok.text, "true")) return .{ .int = 1 };
                if (std.mem.eql(u8, tok.text, "false")) return .{ .int = 0 };
                if (p.config.decls.get(tok.text)) |d| return d.value;
                try p.warn(.unknown_identifier, tok.line, tok.text);
                return .{ .int = 0 };
            },
            .punct => if (std.mem.eql(u8, tok.text, "(")) {
                p.advance();
                const v = try p.expression();
                try p.expectPunct(")");
                return v;
            } else return error.Syntax,
            else => return error.Syntax,
        }
    }
};

fn isQualifier(word: []const u8) bool {
    for ([_][]const u8{ "const", "unsigned", "signed", "static", "extern" }) |q| {
        if (std.mem.eql(u8, word, q)) return true;
    }
    return false;
}

fn isFloatType(type_name: []const u8) bool {
    return std.mem.eql(u8, type_name, "float") or std.mem.eql(u8, type_name, "double");
}

fn isIntType(type_name: []const u8) bool {
    for ([_][]const u8{ "int", "long", "short", "bool", "BOOL", "char" }) |t| {
        if (std.mem.eql(u8, type_name, t)) return true;
    }
    return false;
}

/// Converts a scalar to the declared type, like C assignment does.
fn coerce(type_name: []const u8, v: Value) Value {
    if (isFloatType(type_name)) {
        if (v.asFloat()) |f| return .{ .float = f };
    } else if (isIntType(type_name)) {
        if (v == .float) return .{ .int = v.asInt() orelse 0 };
    }
    return v;
}

fn arith(op: u8, a: Value, b: Value) error{Syntax}!Value {
    if (a == .int and b == .int) {
        const x = a.int;
        const y = b.int;
        return .{ .int = switch (op) {
            '+' => x +% y,
            '-' => x -% y,
            '*' => x *% y,
            '/' => if (y == 0) 0 else @divTrunc(x, y),
            else => unreachable,
        } };
    }
    const x = a.asFloat() orelse return error.Syntax;
    const y = b.asFloat() orelse return error.Syntax;
    return .{ .float = switch (op) {
        '+' => x + y,
        '-' => x - y,
        '*' => x * y,
        '/' => x / y,
        else => unreachable,
    } };
}

fn parseNumber(text: []const u8) ?Value {
    var s = text;
    const is_hex = s.len > 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X');
    if (!is_hex) {
        while (s.len > 1 and (s[s.len - 1] == 'f' or s[s.len - 1] == 'F' or s[s.len - 1] == 'l' or s[s.len - 1] == 'L' or s[s.len - 1] == 'u' or s[s.len - 1] == 'U')) s = s[0 .. s.len - 1];
    }
    if (std.fmt.parseInt(i64, s, 0)) |i| return .{ .int = i } else |_| {}
    if (is_hex) return null;
    const f = std.fmt.parseFloat(f64, s) catch return null;
    return .{ .float = f };
}

const testing = std.testing;

test "declarations, expressions and references" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var cfg: Config = .{};
    const src =
        \\// comment
        \\#define MAX_DILITHIUM 100000
        \\#define cfgINTRO_MOVIE_NAME "Intro.bik"
        \\#define ENGLISH
        \\float cfgDEFEND_TIME = 60.0 * 60.0;
        \\float INITIAL_SCROLL_SPEED = 1;                // int literal into a float
        \\int SCROLL = 7 / 2;
        \\int TRUNC = 2.9;
        \\float FAR = 1000.0;
        \\float SCALE = FAR*0.02;
        \\float NEG = -(3 + .5f);
        \\char MISSIONS_DIRECTORY[256] = ".\missions";
        \\int LETTER = 'S';
        \\int ESCAPED = '\0';
        \\/* block
        \\   comment */ int AFTER = MAX_DILITHIUM;
    ;
    try parse(arena_state.allocator(), &cfg, "t.h", src, null);
    try testing.expectEqual(@as(usize, 0), cfg.warnings.items.len);
    try testing.expectEqual(@as(?f64, 3600.0), cfg.getFloat("cfgDEFEND_TIME"));
    try testing.expectEqual(Value{ .float = 1.0 }, cfg.get("INITIAL_SCROLL_SPEED").?);
    try testing.expectEqual(@as(?i64, 3), cfg.getInt("SCROLL"));
    try testing.expectEqual(Value{ .int = 2 }, cfg.get("TRUNC").?);
    try testing.expectApproxEqAbs(@as(f64, 20.0), cfg.getFloat("SCALE").?, 1e-9);
    try testing.expectEqual(@as(?f64, -3.5), cfg.getFloat("NEG"));
    try testing.expectEqualStrings(".\\missions", cfg.getString("MISSIONS_DIRECTORY").?);
    try testing.expectEqual(@as(?i64, 'S'), cfg.getInt("LETTER"));
    try testing.expectEqual(@as(?i64, 0), cfg.getInt("ESCAPED"));
    try testing.expectEqualStrings("Intro.bik", cfg.getString("cfgINTRO_MOVIE_NAME").?);
    try testing.expectEqual(@as(?i64, 1), cfg.getInt("ENGLISH"));
    try testing.expectEqual(@as(?i64, 100000), cfg.getInt("AFTER"));
}

test "struct tables with brace elision and multi-line strings" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var cfg: Config = .{};
    const src =
        \\struct Entry
        \\{
        \\    char key_string[500];
        \\    char translation_string[500];
        \\};
        \\#define MAX_STRINGS 2500
        \\Entry translations[MAX_STRINGS] =
        \\{
        \\    "GUI_A",    "t",
        \\    "MISSION_1",     "USS Enterprise
        \\Location: Alpha Quadrant",
        \\    { "GUI_B", "b" },
        \\};
    ;
    try parse(arena_state.allocator(), &cfg, "s.h", src, null);
    try testing.expectEqual(@as(usize, 0), cfg.warnings.items.len);
    var rows = cfg.rows("translations").?;
    try testing.expectEqualStrings("t", rows.next().?[1].string);
    try testing.expectEqualStrings("USS Enterprise\nLocation: Alpha Quadrant", rows.next().?[1].string);
    try testing.expectEqualStrings("GUI_B", rows.next().?[0].string);
    try testing.expectEqual(@as(?[]const Value, null), rows.next());
}

test "includes, missing includes and recovery" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const Files = struct {
        fn read(_: *anyopaque, name: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, name, "ART_CFG.h")) return "float STAR_FAR = 500.0;\n";
            return null;
        }
    };
    var dummy: u8 = 0;
    var cfg: Config = .{};
    const src =
        \\#include "ART_CFG.h"
        \\#include "Light_Definitions.h"
        \\float S = STAR_FAR * 2;
        \\Real_Light lights[MAX_LIGHTS] = { "Overhead", 0, 0.4, };
        \\int broken = = 3;
        \\int after = 5;
    ;
    try parse(arena_state.allocator(), &cfg, "RTS_CFG.h", src, .{ .context = &dummy, .read = Files.read });
    try testing.expectEqual(@as(?f64, 1000.0), cfg.getFloat("S"));
    try testing.expectEqual(@as(usize, 3), cfg.get("lights").?.list.len);
    try testing.expectEqual(@as(?i64, 5), cfg.getInt("after"));
    const w = cfg.warnings.items;
    try testing.expectEqual(@as(usize, 3), w.len);
    try testing.expectEqual(Warning.Kind.missing_include, w[0].kind);
    try testing.expectEqual(Warning.Kind.unknown_identifier, w[1].kind); // MAX_LIGHTS
    try testing.expectEqual(Warning.Kind.syntax_error, w[2].kind);
}
