//! Portable Executable (PE32) reader for the mission scripts: each
//! campaign mission is a pair of 32-bit x86 Windows DLLs in missions/
//! (`<map>S.dsl` script, `<map>R.drl` rules). This reads what a loader
//! needs: headers, sections, exports and imports. Running them needs an
//! x86 host and the game's `ScriptInterface` (see docs/PLAN.md phase 5).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Section = struct {
    name: []const u8,
    virtual_address: u32,
    virtual_size: u32,
    raw_offset: u32,
    raw_size: u32,
    characteristics: u32,
};

pub const Export = struct {
    name: []const u8,
    ordinal: u16,
    rva: u32,
};

pub const Import = struct {
    dll: []const u8,
    /// Function name, or null when imported by ordinal.
    name: ?[]const u8,
    ordinal: u16 = 0,
    /// RVA of the import address table slot the loader fills in.
    iat_rva: u32 = 0,
};

/// Data directory entry (RVA and size; 0 when absent).
pub const Directory = struct { rva: u32 = 0, size: u32 = 0 };

pub const Pe = struct {
    machine: u16,
    image_base: u32,
    entry_rva: u32,
    is_dll: bool,
    size_of_image: u32 = 0,
    size_of_headers: u32 = 0,
    /// Base relocations (directory 5) and thread-local storage (9).
    relocations: Directory = .{},
    tls: Directory = .{},
    sections: []Section,
    exports: []Export,
    imports: []Import,
};

pub const Error = error{ NotPe, Unsupported, Truncated } || Allocator.Error;

fn rd(comptime T: type, bytes: []const u8, at: usize) Error!T {
    if (at + @sizeOf(T) > bytes.len) return error.Truncated;
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

/// File offset of a relative virtual address.
pub fn offsetOf(sections: []const Section, rva: u32) ?usize {
    for (sections) |s| {
        const size = @max(s.virtual_size, s.raw_size);
        if (rva >= s.virtual_address and rva < s.virtual_address + size) {
            const off = rva - s.virtual_address;
            if (off >= s.raw_size) return null;
            return s.raw_offset + off;
        }
    }
    return null;
}

fn cString(bytes: []const u8, at: usize) []const u8 {
    if (at >= bytes.len) return "";
    const end = std.mem.indexOfScalarPos(u8, bytes, at, 0) orelse bytes.len;
    return bytes[at..end];
}

pub fn parse(arena: Allocator, bytes: []const u8) Error!Pe {
    if (bytes.len < 0x40 or !std.mem.eql(u8, bytes[0..2], "MZ")) return error.NotPe;
    const pe_off = try rd(u32, bytes, 0x3c);
    if (pe_off + 24 > bytes.len or !std.mem.eql(u8, bytes[pe_off..][0..4], "PE\x00\x00")) return error.NotPe;
    const coff = pe_off + 4;
    const machine = try rd(u16, bytes, coff);
    const nsec = try rd(u16, bytes, coff + 2);
    const opt_size = try rd(u16, bytes, coff + 16);
    const chars = try rd(u16, bytes, coff + 18);
    const opt = coff + 20;
    if (try rd(u16, bytes, opt) != 0x10b) return error.Unsupported; // PE32 only
    const entry = try rd(u32, bytes, opt + 16);
    const image_base = try rd(u32, bytes, opt + 28);
    const ndirs = try rd(u32, bytes, opt + 92);
    const dirs = opt + 96;
    const export_rva = if (ndirs > 0) try rd(u32, bytes, dirs) else 0;
    const import_rva = if (ndirs > 1) try rd(u32, bytes, dirs + 8) else 0;
    const reloc_dir: Directory = if (ndirs > 5) .{ .rva = try rd(u32, bytes, dirs + 40), .size = try rd(u32, bytes, dirs + 44) } else .{};
    const tls_dir: Directory = if (ndirs > 9) .{ .rva = try rd(u32, bytes, dirs + 72), .size = try rd(u32, bytes, dirs + 76) } else .{};
    const size_of_image = try rd(u32, bytes, opt + 56);
    const size_of_headers = try rd(u32, bytes, opt + 60);

    const sec_at = opt + opt_size;
    const sections = try arena.alloc(Section, nsec);
    for (sections, 0..) |*s, i| {
        const at = sec_at + i * 40;
        if (at + 40 > bytes.len) return error.Truncated;
        s.* = .{
            .name = std.mem.sliceTo(bytes[at..][0..8], 0),
            .virtual_size = try rd(u32, bytes, at + 8),
            .virtual_address = try rd(u32, bytes, at + 12),
            .raw_size = try rd(u32, bytes, at + 16),
            .raw_offset = try rd(u32, bytes, at + 20),
            .characteristics = try rd(u32, bytes, at + 36),
        };
    }

    var exports: std.ArrayList(Export) = .empty;
    if (export_rva != 0) if (offsetOf(sections, export_rva)) |ed| {
        const base = try rd(u32, bytes, ed + 16);
        const nfuncs = try rd(u32, bytes, ed + 20);
        const nnames = try rd(u32, bytes, ed + 24);
        const funcs = offsetOf(sections, try rd(u32, bytes, ed + 28)) orelse 0;
        const names = offsetOf(sections, try rd(u32, bytes, ed + 32)) orelse 0;
        const ords = offsetOf(sections, try rd(u32, bytes, ed + 36)) orelse 0;
        if (funcs != 0 and names != 0 and ords != 0) {
            for (0..@min(nnames, 65536)) |i| {
                const name_off = offsetOf(sections, try rd(u32, bytes, names + i * 4)) orelse continue;
                const idx = try rd(u16, bytes, ords + i * 2);
                if (idx >= nfuncs) continue;
                try exports.append(arena, .{ .name = cString(bytes, name_off), .ordinal = @intCast(base + idx), .rva = try rd(u32, bytes, funcs + @as(usize, idx) * 4) });
            }
        }
    };

    var imports: std.ArrayList(Import) = .empty;
    if (import_rva != 0) if (offsetOf(sections, import_rva)) |first| {
        var d = first;
        while (true) : (d += 20) {
            const lookup = try rd(u32, bytes, d);
            const name_rva = try rd(u32, bytes, d + 12);
            const iat = try rd(u32, bytes, d + 16);
            if (name_rva == 0) break;
            const dll = cString(bytes, offsetOf(sections, name_rva) orelse break);
            var t = offsetOf(sections, if (lookup != 0) lookup else iat) orelse break;
            var slot: u32 = iat;
            while (true) : ({
                t += 4;
                slot += 4;
            }) {
                const entry_v = try rd(u32, bytes, t);
                if (entry_v == 0) break;
                if (entry_v & 0x8000_0000 != 0) {
                    try imports.append(arena, .{ .dll = dll, .name = null, .ordinal = @truncate(entry_v), .iat_rva = slot });
                } else {
                    const hint = offsetOf(sections, entry_v) orelse continue;
                    try imports.append(arena, .{ .dll = dll, .name = cString(bytes, hint + 2), .iat_rva = slot });
                }
            }
        }
    };

    return .{
        .machine = machine,
        .image_base = image_base,
        .entry_rva = entry,
        .is_dll = chars & 0x2000 != 0,
        .size_of_image = size_of_image,
        .size_of_headers = size_of_headers,
        .relocations = reloc_dir,
        .tls = tls_dir,
        .sections = sections,
        .exports = exports.items,
        .imports = imports.items,
    };
}

test "rejects non-PE data" {
    try std.testing.expectError(error.NotPe, parse(std.testing.allocator, "not a pe file at all, just text...................................."));
}

test "minimal PE32 DLL with one export and one import" {
    // Built by hand: headers, one section ".x" at RVA 0x1000 (file 0x200)
    // holding an export directory and an import descriptor.
    var b: [0x400]u8 = @splat(0);
    b[0] = 'M';
    b[1] = 'Z';
    std.mem.writeInt(u32, b[0x3c..][0..4], 0x40, .little);
    @memcpy(b[0x40..][0..4], "PE\x00\x00");
    const coff = 0x44;
    std.mem.writeInt(u16, b[coff..][0..2], 0x14c, .little);
    std.mem.writeInt(u16, b[coff + 2 ..][0..2], 1, .little);
    std.mem.writeInt(u16, b[coff + 16 ..][0..2], 224, .little);
    std.mem.writeInt(u16, b[coff + 18 ..][0..2], 0x2102, .little);
    const opt = coff + 20;
    std.mem.writeInt(u16, b[opt..][0..2], 0x10b, .little);
    std.mem.writeInt(u32, b[opt + 16 ..][0..4], 0x1100, .little);
    std.mem.writeInt(u32, b[opt + 28 ..][0..4], 0x1000_0000, .little);
    std.mem.writeInt(u32, b[opt + 92 ..][0..4], 16, .little);
    std.mem.writeInt(u32, b[opt + 96 ..][0..4], 0x1000, .little); // exports
    std.mem.writeInt(u32, b[opt + 104 ..][0..4], 0x1080, .little); // imports
    const sec = opt + 224;
    @memcpy(b[sec..][0..2], ".x");
    std.mem.writeInt(u32, b[sec + 8 ..][0..4], 0x200, .little);
    std.mem.writeInt(u32, b[sec + 12 ..][0..4], 0x1000, .little);
    std.mem.writeInt(u32, b[sec + 16 ..][0..4], 0x200, .little);
    std.mem.writeInt(u32, b[sec + 20 ..][0..4], 0x200, .little);
    const f = 0x200; // RVA 0x1000
    // Export directory: base 1, 1 function, 1 name.
    std.mem.writeInt(u32, b[f + 16 ..][0..4], 1, .little);
    std.mem.writeInt(u32, b[f + 20 ..][0..4], 1, .little);
    std.mem.writeInt(u32, b[f + 24 ..][0..4], 1, .little);
    std.mem.writeInt(u32, b[f + 28 ..][0..4], 0x1040, .little);
    std.mem.writeInt(u32, b[f + 32 ..][0..4], 0x1044, .little);
    std.mem.writeInt(u32, b[f + 36 ..][0..4], 0x1048, .little);
    std.mem.writeInt(u32, b[f + 0x40 ..][0..4], 0x1234, .little);
    std.mem.writeInt(u32, b[f + 0x44 ..][0..4], 0x1050, .little);
    @memcpy(b[f + 0x50 ..][0..10], "ScriptInit");
    // Import descriptor -> KERNEL32.dll!Sleep.
    std.mem.writeInt(u32, b[f + 0x80 ..][0..4], 0x10c0, .little);
    std.mem.writeInt(u32, b[f + 0x80 + 12 ..][0..4], 0x10d0, .little);
    std.mem.writeInt(u32, b[f + 0x80 + 16 ..][0..4], 0x10c0, .little);
    std.mem.writeInt(u32, b[f + 0xc0 ..][0..4], 0x10e0, .little);
    @memcpy(b[f + 0xd0 ..][0..12], "KERNEL32.dll");
    @memcpy(b[f + 0xe2 ..][0..5], "Sleep");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const pe = try parse(arena.allocator(), &b);
    try std.testing.expect(pe.is_dll);
    try std.testing.expectEqual(@as(u32, 0x1000_0000), pe.image_base);
    try std.testing.expectEqual(@as(usize, 1), pe.exports.len);
    try std.testing.expectEqualStrings("ScriptInit", pe.exports[0].name);
    try std.testing.expectEqual(@as(u32, 0x1234), pe.exports[0].rva);
    try std.testing.expectEqual(@as(usize, 1), pe.imports.len);
    try std.testing.expectEqualStrings("KERNEL32.dll", pe.imports[0].dll);
    try std.testing.expectEqualStrings("Sleep", pe.imports[0].name.?);
    try std.testing.expectEqual(@as(u32, 0x10c0), pe.imports[0].iat_rva);
}
