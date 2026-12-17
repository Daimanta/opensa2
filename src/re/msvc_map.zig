//! Parser for MSVC 6 linker map files (`armada2.map`).
//!
//! The map lists every public and static symbol with its segment:offset,
//! virtual address, and the object file it came from. That makes it the
//! quickest index of the original engine's structure.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Address = struct {
    segment: u16,
    offset: u32,
};

pub const Section = struct {
    start: Address,
    length: u32,
    name: []const u8,
    class: []const u8,
};

pub const Symbol = struct {
    address: Address,
    /// Mangled name exactly as in the map.
    name: []const u8,
    /// Rva+Base column: the virtual address at the preferred load address.
    va: u32,
    is_function: bool,
    is_inline: bool,
    /// From the "Static symbols" section rather than "Publics by Value".
    is_static: bool,
    /// Library for symbols linked from a .lib (`MSVCRT`), else null.
    library: ?[]const u8,
    /// Object file (`Craft.obj`) or DLL import (`KERNEL32.dll`).
    object: []const u8,
};

pub const MapFile = struct {
    module_name: []const u8 = "",
    timestamp: u32 = 0,
    timestamp_text: []const u8 = "",
    preferred_load_address: u32 = 0,
    entry_point: ?Address = null,
    sections: []Section = &.{},
    symbols: []Symbol = &.{},
    /// Lines inside a symbol table that could not be parsed.
    skipped_lines: usize = 0,
};

/// String fields point into `text`, so it must outlive the result.
/// Slices are allocated with `gpa`; free them with `deinit` or use an arena.
pub fn parse(gpa: Allocator, text: []const u8) Allocator.Error!MapFile {
    var result: MapFile = .{};
    var sections: std.ArrayList(Section) = .empty;
    errdefer sections.deinit(gpa);
    var symbols: std.ArrayList(Symbol) = .empty;
    errdefer symbols.deinit(gpa);

    const State = enum { header, sections, publics, statics, done };
    var state: State = .header;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;

        if (std.mem.startsWith(u8, line, "Timestamp is ")) {
            const rest = line["Timestamp is ".len..];
            const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
            result.timestamp = std.fmt.parseInt(u32, rest[0..end], 16) catch 0;
            if (std.mem.indexOfScalar(u8, rest, '(')) |open| {
                if (std.mem.lastIndexOfScalar(u8, rest, ')')) |close| {
                    if (close > open) result.timestamp_text = rest[open + 1 .. close];
                }
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "Preferred load address is ")) {
            result.preferred_load_address = std.fmt.parseInt(u32, line["Preferred load address is ".len..], 16) catch 0;
            continue;
        }
        if (std.mem.startsWith(u8, line, "Start ") and std.mem.indexOf(u8, line, "Length") != null) {
            state = .sections;
            continue;
        }
        if (std.mem.startsWith(u8, line, "Address ") and std.mem.indexOf(u8, line, "Publics by Value") != null) {
            state = .publics;
            continue;
        }
        if (std.mem.startsWith(u8, line, "entry point at")) {
            var it = std.mem.tokenizeAny(u8, line, " \t");
            var last: []const u8 = "";
            while (it.next()) |tok| last = tok;
            result.entry_point = parseAddress(last);
            continue;
        }
        if (std.mem.eql(u8, line, "Static symbols")) {
            state = .statics;
            continue;
        }
        if (std.mem.startsWith(u8, line, "FIXUPS:")) {
            state = .done;
            continue;
        }

        switch (state) {
            .header => if (result.module_name.len == 0) {
                result.module_name = line;
            },
            .sections => if (parseSection(line)) |section| {
                try sections.append(gpa, section);
            },
            .publics, .statics => if (parseSymbol(line, state == .statics)) |symbol| {
                try symbols.append(gpa, symbol);
            } else {
                result.skipped_lines += 1;
            },
            .done => {},
        }
    }

    result.sections = try sections.toOwnedSlice(gpa);
    result.symbols = try symbols.toOwnedSlice(gpa);
    return result;
}

pub fn deinit(map: *MapFile, gpa: Allocator) void {
    gpa.free(map.sections);
    gpa.free(map.symbols);
    map.* = undefined;
}

pub fn parseAddress(text: []const u8) ?Address {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return null;
    return .{
        .segment = std.fmt.parseInt(u16, text[0..colon], 16) catch return null,
        .offset = std.fmt.parseInt(u32, text[colon + 1 ..], 16) catch return null,
    };
}

fn parseSection(line: []const u8) ?Section {
    // " 0001:00000000 00298402H .text                   CODE"
    var it = std.mem.tokenizeAny(u8, line, " \t");
    const start = parseAddress(it.next() orelse return null) orelse return null;
    const len_text = it.next() orelse return null;
    if (len_text.len < 2 or len_text[len_text.len - 1] != 'H') return null;
    const length = std.fmt.parseInt(u32, len_text[0 .. len_text.len - 1], 16) catch return null;
    const name = it.next() orelse return null;
    const class = it.next() orelse "";
    return .{ .start = start, .length = length, .name = name, .class = class };
}

fn parseSymbol(line: []const u8, is_static: bool) ?Symbol {
    // " 0001:000071c0       ??0timer_int@@QAE@XZ       004081c0 f   timer_int.obj"
    // " 0001:00007370       ?update@timer_list@@QAEXM@Z 00408370 f i timer_int.obj"
    var it = std.mem.tokenizeAny(u8, line, " \t");
    const address = parseAddress(it.next() orelse return null) orelse return null;
    const name = it.next() orelse return null;
    const va = std.fmt.parseInt(u32, it.next() orelse return null, 16) catch return null;

    var is_function = false;
    var is_inline = false;
    var object: ?[]const u8 = null;
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "f")) {
            is_function = true;
        } else if (std.mem.eql(u8, tok, "i")) {
            is_inline = true;
        } else {
            object = tok;
        }
    }
    const obj = object orelse return null;

    var library: ?[]const u8 = null;
    var object_name = obj;
    if (std.mem.indexOfScalar(u8, obj, ':')) |colon| {
        library = obj[0..colon];
        object_name = obj[colon + 1 ..];
    }
    return .{
        .address = address,
        .name = name,
        .va = va,
        .is_function = is_function,
        .is_inline = is_inline,
        .is_static = is_static,
        .library = library,
        .object = object_name,
    };
}

const testing = std.testing;

test "parse a small map" {
    const text =
        " Armada2\r\n" ++
        "\r\n" ++
        " Timestamp is 3c4c76bd (Mon Jan 21 15:14:53 2002)\r\n" ++
        "\r\n" ++
        " Preferred load address is 00400000\r\n" ++
        "\r\n" ++
        " Start         Length     Name                   Class\r\n" ++
        " 0001:00000000 00298402H .text                   CODE\r\n" ++
        " 0002:00000000 000161d0H .rdata                  DATA\r\n" ++
        "\r\n" ++
        "  Address         Publics by Value              Rva+Base     Lib:Object\r\n" ++
        "\r\n" ++
        " 0001:000071c0       ??0timer_int@@QAE@XZ       004081c0 f   timer_int.obj\r\n" ++
        " 0001:000073a0       ??1timer_list@@QAE@XZ      004083a0 f i timer_int.obj\r\n" ++
        " 0004:00000a40       __imp__HeapDestroy@4       005f0a40     kernel32:KERNEL32.dll\r\n" ++
        "\r\n" ++
        " entry point at        0001:002723c0\r\n" ++
        "\r\n" ++
        " Static symbols\r\n" ++
        "\r\n" ++
        " 0001:00001000       _helper                    00402000 f   Craft.obj\r\n" ++
        "\r\n" ++
        "FIXUPS: 26ebe2 17 11 1f\r\n";

    var map = try parse(testing.allocator, text);
    defer deinit(&map, testing.allocator);

    try testing.expectEqualStrings("Armada2", map.module_name);
    try testing.expectEqual(@as(u32, 0x3c4c76bd), map.timestamp);
    try testing.expectEqualStrings("Mon Jan 21 15:14:53 2002", map.timestamp_text);
    try testing.expectEqual(@as(u32, 0x400000), map.preferred_load_address);
    try testing.expectEqual(Address{ .segment = 1, .offset = 0x2723c0 }, map.entry_point.?);
    try testing.expectEqual(@as(usize, 2), map.sections.len);
    try testing.expectEqualStrings(".rdata", map.sections[1].name);
    try testing.expectEqual(@as(usize, 4), map.symbols.len);
    try testing.expectEqual(@as(usize, 0), map.skipped_lines);

    const s1 = map.symbols[1];
    try testing.expect(s1.is_function and s1.is_inline and !s1.is_static);
    try testing.expectEqual(@as(u32, 0x4083a0), s1.va);

    const imp = map.symbols[2];
    try testing.expect(!imp.is_function);
    try testing.expectEqualStrings("kernel32", imp.library.?);
    try testing.expectEqualStrings("KERNEL32.dll", imp.object);

    try testing.expect(map.symbols[3].is_static);
    try testing.expectEqualStrings("Craft.obj", map.symbols[3].object);
}
