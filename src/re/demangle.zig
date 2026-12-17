//! A deliberately small MSVC (Visual C++ 6) name demangler.
//!
//! It recovers the qualified name (`AiMission::GetCurrent`) and what kind
//! of symbol it is (method, constructor, virtual, global variable...), and
//! ignores parameter and return types. That is enough to group armada2.map's
//! symbols by class and find each class's API, such as `ScriptInterface`.
//! Templates and function-local names are reported as `.unparsed`; Ghidra
//! handles those properly once the PDB is loaded.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Access = enum { private, protected, public };

pub const Kind = enum {
    /// Plain C symbol, not C++-mangled (e.g. `_main`).
    c_symbol,
    global_function,
    method,
    static_method,
    virtual_method,
    constructor,
    destructor,
    operator,
    global_variable,
    static_member,
    vftable,
    vbtable,
    /// Compiler-generated helper (RTTI descriptors, deleting destructors...).
    compiler_generated,
    /// Mangled, but uses features this demangler skips (templates etc.).
    unparsed,
};

pub const Symbol = struct {
    kind: Kind,
    /// `Class::method`, `Outer::Inner::~Inner`, `operator new`, ...
    qualified: []const u8,
    /// Enclosing scope (`Outer::Inner`), or null at global scope.
    scope: ?[]const u8,
    /// The last name component.
    name: []const u8,
    access: ?Access = null,
};

/// Strings in the result are allocated with `arena` (or point into `mangled`).
pub fn demangle(arena: Allocator, mangled: []const u8) Allocator.Error!Symbol {
    if (mangled.len == 0 or mangled[0] != '?') return cSymbol(mangled);
    if (std.mem.startsWith(u8, mangled, "??_R")) {
        // RTTI type/class/base descriptors: their own encoding, never
        // interesting by name. Ghidra decodes them from the PDB.
        return .{ .kind = .compiler_generated, .qualified = mangled, .scope = null, .name = "`RTTI descriptor'" };
    }
    var p: Parser = .{ .s = mangled, .pos = 1 };
    return p.parse(arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => .{ .kind = .unparsed, .qualified = mangled, .scope = null, .name = mangled },
    };
}

fn cSymbol(raw: []const u8) Symbol {
    var name = raw;
    // __cdecl adds one leading underscore, __stdcall adds `_name@N`.
    if (std.mem.startsWith(u8, name, "_")) name = name[1..];
    if (std.mem.lastIndexOfScalar(u8, name, '@')) |at| {
        const suffix = name[at + 1 ..];
        if (suffix.len > 0 and for (suffix) |c| {
            if (!std.ascii.isDigit(c)) break false;
        } else true) name = name[0..at];
    }
    return .{ .kind = .c_symbol, .qualified = name, .scope = null, .name = name };
}

const Special = enum { none, constructor, destructor, operator, vftable, vbtable, compiler_generated };

const Parser = struct {
    s: []const u8,
    pos: usize,
    backrefs: [10][]const u8 = undefined,
    backref_count: usize = 0,

    const Error = error{ Unsupported, OutOfMemory };

    fn parse(p: *Parser, arena: Allocator) Error!Symbol {
        var special: Special = .none;
        var special_name: []const u8 = "";

        if (p.peek() == '?') {
            p.pos += 1;
            const code = p.next() orelse return error.Unsupported;
            switch (code) {
                '0' => special = .constructor,
                '1' => special = .destructor,
                '$' => return error.Unsupported, // template function
                '_' => {
                    const code2 = p.next() orelse return error.Unsupported;
                    switch (code2) {
                        '7' => special = .vftable,
                        '8' => special = .vbtable,
                        'R' => return error.Unsupported, // RTTI descriptors
                        else => if (underscoreOperator(code2)) |op| {
                            special = .operator;
                            special_name = op;
                        } else {
                            special = .compiler_generated;
                            special_name = compilerGeneratedName(code2);
                        },
                    }
                },
                else => {
                    special = .operator;
                    special_name = operatorName(code) orelse return error.Unsupported;
                },
            }
        }

        // Name fragments, innermost first, ending at an empty fragment ("@").
        var fragments: [16][]const u8 = undefined;
        var count: usize = 0;
        if (special == .none) {
            fragments[0] = try p.fragment();
            count = 1;
        }
        while (true) {
            if (p.peek() == '@') {
                p.pos += 1;
                break;
            }
            if (p.pos >= p.s.len or count == fragments.len) return error.Unsupported;
            fragments[count] = try p.fragment();
            count += 1;
        }

        // fragments[0] is the name (for ordinary symbols); the rest are
        // scopes innermost-first. Build "Outer::Inner".
        const scope_parts = if (special == .none) fragments[1..count] else fragments[0..count];
        const scope = if (scope_parts.len == 0) null else try joinReversed(arena, scope_parts);
        const class_name = if (scope_parts.len > 0) scope_parts[0] else "";

        var kind: Kind = undefined;
        var access: ?Access = null;
        const type_code = p.peek() orelse return error.Unsupported;
        switch (type_code) {
            'A'...'X' => {
                const n = type_code - 'A';
                access = switch (n / 8) {
                    0 => .private,
                    1 => .protected,
                    else => .public,
                };
                kind = switch ((n % 8) / 2) {
                    0 => .method,
                    1 => .static_method,
                    2 => .virtual_method,
                    else => .compiler_generated, // adjustor thunk
                };
            },
            'Y', 'Z' => kind = .global_function,
            '0', '1', '2' => {
                kind = .static_member;
                access = switch (type_code) {
                    '0' => .private,
                    '1' => .protected,
                    else => .public,
                };
            },
            '3' => kind = .global_variable,
            '6' => kind = .vftable,
            '7' => kind = .vbtable,
            else => kind = .compiler_generated,
        }

        const name: []const u8 = switch (special) {
            .none => fragments[0],
            .constructor => blk: {
                kind = .constructor;
                break :blk class_name;
            },
            .destructor => blk: {
                kind = .destructor;
                break :blk try std.fmt.allocPrint(arena, "~{s}", .{class_name});
            },
            .operator => blk: {
                kind = .operator;
                break :blk special_name;
            },
            .vftable => blk: {
                kind = .vftable;
                break :blk "`vftable'";
            },
            .vbtable => blk: {
                kind = .vbtable;
                break :blk "`vbtable'";
            },
            .compiler_generated => blk: {
                kind = .compiler_generated;
                break :blk special_name;
            },
        };

        const qualified = if (scope) |sc|
            try std.fmt.allocPrint(arena, "{s}::{s}", .{ sc, name })
        else
            name;
        return .{ .kind = kind, .qualified = qualified, .scope = scope, .name = name, .access = access };
    }

    fn fragment(p: *Parser) Error![]const u8 {
        const c = p.peek() orelse return error.Unsupported;
        if (std.ascii.isDigit(c)) {
            p.pos += 1;
            const i = c - '0';
            if (i >= p.backref_count) return error.Unsupported;
            return p.backrefs[i];
        }
        if (c == '?') return error.Unsupported; // template or nested name
        const end = std.mem.indexOfScalarPos(u8, p.s, p.pos, '@') orelse return error.Unsupported;
        const frag = p.s[p.pos..end];
        p.pos = end + 1;
        if (p.backref_count < p.backrefs.len) {
            p.backrefs[p.backref_count] = frag;
            p.backref_count += 1;
        }
        return frag;
    }

    fn peek(p: *const Parser) ?u8 {
        return if (p.pos < p.s.len) p.s[p.pos] else null;
    }

    fn next(p: *Parser) ?u8 {
        const c = p.peek() orelse return null;
        p.pos += 1;
        return c;
    }
};

fn joinReversed(arena: Allocator, parts: []const []const u8) Allocator.Error![]const u8 {
    var len: usize = 0;
    for (parts) |part| len += part.len;
    len += 2 * (parts.len - 1);
    const out = try arena.alloc(u8, len);
    var w: usize = 0;
    var i = parts.len;
    while (i > 0) {
        i -= 1;
        @memcpy(out[w..][0..parts[i].len], parts[i]);
        w += parts[i].len;
        if (i > 0) {
            @memcpy(out[w..][0..2], "::");
            w += 2;
        }
    }
    return out;
}

fn operatorName(code: u8) ?[]const u8 {
    return switch (code) {
        '2' => "operator new",
        '3' => "operator delete",
        '4' => "operator=",
        '5' => "operator>>",
        '6' => "operator<<",
        '7' => "operator!",
        '8' => "operator==",
        '9' => "operator!=",
        'A' => "operator[]",
        'B' => "operator cast",
        'C' => "operator->",
        'D' => "operator*",
        'E' => "operator++",
        'F' => "operator--",
        'G' => "operator-",
        'H' => "operator+",
        'I' => "operator&",
        'J' => "operator->*",
        'K' => "operator/",
        'L' => "operator%",
        'M' => "operator<",
        'N' => "operator<=",
        'O' => "operator>",
        'P' => "operator>=",
        'Q' => "operator,",
        'R' => "operator()",
        'S' => "operator~",
        'T' => "operator^",
        'U' => "operator|",
        'V' => "operator&&",
        'W' => "operator||",
        'X' => "operator*=",
        'Y' => "operator+=",
        'Z' => "operator-=",
        else => null,
    };
}

fn underscoreOperator(code: u8) ?[]const u8 {
    return switch (code) {
        '0' => "operator/=",
        '1' => "operator%=",
        '2' => "operator>>=",
        '3' => "operator<<=",
        '4' => "operator&=",
        '5' => "operator|=",
        '6' => "operator^=",
        'U' => "operator new[]",
        'V' => "operator delete[]",
        else => null,
    };
}

fn compilerGeneratedName(code: u8) []const u8 {
    return switch (code) {
        'G' => "`scalar deleting destructor'",
        'E' => "`vector deleting destructor'",
        'D' => "`vbase destructor'",
        'F' => "`default constructor closure'",
        else => "`compiler generated'",
    };
}

const testing = std.testing;

fn expectSym(mangled: []const u8, kind: Kind, qualified: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const sym = try demangle(arena_state.allocator(), mangled);
    try testing.expectEqual(kind, sym.kind);
    try testing.expectEqualStrings(qualified, sym.qualified);
}

test "methods and access" {
    try expectSym("?CreateObject@AiMission@@SAPAVSObject@@XZ", .static_method, "AiMission::CreateObject");
    try expectSym("?GetRtimeClass@AiMission@@UAEPAVRtimeClass@@XZ", .virtual_method, "AiMission::GetRtimeClass");
    try expectSym("?update@timer_list@@QAEXM@Z", .method, "timer_list::update");
}

test "constructors, destructors, globals" {
    try expectSym("??0AiMissionClass@@QAE@PAD@Z", .constructor, "AiMissionClass::AiMissionClass");
    try expectSym("??1timer_int@@UAE@XZ", .destructor, "timer_int::~timer_int");
    try expectSym("?Trash_Action_Scripts@@YAXH@Z", .global_function, "Trash_Action_Scripts");
    try expectSym("?g_pSI@@3PAVScriptInterface@@A", .global_variable, "g_pSI");
    try expectSym("??_7Craft@@6B@", .vftable, "Craft::`vftable'");
}

test "nested scopes and back-references" {
    try expectSym("?Foo@Inner@Outer@@QAEXXZ", .method, "Outer::Inner::Foo");
    try expectSym("??4Vec@@QAEAAV0@ABV0@@Z", .operator, "Vec::operator=");
}

test "plain C and unsupported" {
    try expectSym("_main", .c_symbol, "main");
    try expectSym("_WinMain@16", .c_symbol, "WinMain");
    try expectSym("??_R0?AVActionTime@Replay@@@8", .compiler_generated, "??_R0?AVActionTime@Replay@@@8");
    try expectSym("??$max@H@std@@YAABHABH0@Z", .unparsed, "??$max@H@std@@YAABHABH0@Z");
}
