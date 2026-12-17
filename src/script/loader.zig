//! Loader for the mission script DLLs (32-bit x86 PE images).
//!
//! `mapImage` lays an image out in memory the way Windows' loader would:
//! headers and sections at their RVAs, base relocations applied for the
//! actual load address, and every import address table slot filled by a
//! resolver. It is plain data processing, so it runs (and is tested) on
//! any host; only executing the result needs 32-bit x86.
//!
//! `host.zig` puts it to work in a 32-bit Windows build: executable memory,
//! KERNEL32 from the real system, sibling-DLL imports (the rules DLL
//! imports the script DLL) and DllMain.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pe = @import("../formats/pe.zig");

pub const Error = error{
    NotI386Dll,
    ImageTooSmall,
    BadRelocation,
    UnresolvedImport,
    NotRelocatable,
    Unsupported,
} || pe.Error;

/// Provides the address of an imported function or variable.
pub const Resolver = struct {
    context: *anyopaque,
    resolve: *const fn (context: *anyopaque, dll: []const u8, name: ?[]const u8, ordinal: u16) ?u32,
};

pub const Image = struct {
    pe: pe.Pe,
    /// Address the image was mapped for (32-bit).
    base: u32,
    /// The mapped image (`size_of_image` bytes).
    memory: []u8,
    /// Imports the resolver could not provide (left as 0).
    unresolved: usize = 0,

    /// Address of an exported symbol, or null.
    pub fn exportAddress(self: *const Image, name: []const u8) ?u32 {
        for (self.pe.exports) |e| if (std.mem.eql(u8, e.name, name)) return self.base +% e.rva;
        return null;
    }

    pub fn entryAddress(self: *const Image) ?u32 {
        return if (self.pe.entry_rva != 0) self.base +% self.pe.entry_rva else null;
    }
};

/// Maps `file` into `memory` (at least `size_of_image` bytes) as if loaded
/// at `base`. With `strict`, an import the resolver cannot provide is an
/// error; otherwise it is counted in `unresolved` and its slot left 0.
pub fn mapImage(arena: Allocator, file: []const u8, memory: []u8, base: u32, resolver: Resolver, strict: bool) Error!Image {
    const p = try pe.parse(arena, file);
    if (p.machine != 0x14c or !p.is_dll) return error.NotI386Dll;
    if (p.tls.rva != 0) return error.Unsupported; // static TLS: none in the missions
    if (memory.len < p.size_of_image) return error.ImageTooSmall;
    @memset(memory[0..p.size_of_image], 0);
    @memcpy(memory[0..@min(p.size_of_headers, file.len)], file[0..@min(p.size_of_headers, file.len)]);
    for (p.sections) |s| {
        const n = @min(s.raw_size, s.virtual_size);
        const take = if (n == 0) s.raw_size else n;
        if (s.raw_offset + take > file.len or s.virtual_address + take > p.size_of_image) return error.Truncated;
        @memcpy(memory[s.virtual_address..][0..take], file[s.raw_offset..][0..take]);
    }

    // Base relocations: blocks of (page RVA, size, 16-bit entries).
    const delta = base -% p.image_base;
    // Without relocations the image only works at its preferred base.
    if (delta != 0 and p.relocations.size == 0) return error.NotRelocatable;
    if (delta != 0) {
        var at: usize = p.relocations.rva;
        const end = @as(usize, p.relocations.rva) + p.relocations.size;
        while (at + 8 <= end) {
            const page = std.mem.readInt(u32, memory[at..][0..4], .little);
            const size = std.mem.readInt(u32, memory[at + 4 ..][0..4], .little);
            if (size < 8 or at + size > end) return error.BadRelocation;
            var e = at + 8;
            while (e + 2 <= at + size) : (e += 2) {
                const v = std.mem.readInt(u16, memory[e..][0..2], .little);
                const kind = v >> 12;
                const where = page + (v & 0xfff);
                switch (kind) {
                    0 => {}, // padding
                    3 => { // HIGHLOW: 32-bit absolute address
                        if (where + 4 > p.size_of_image) return error.BadRelocation;
                        const old = std.mem.readInt(u32, memory[where..][0..4], .little);
                        std.mem.writeInt(u32, memory[where..][0..4], old +% delta, .little);
                    },
                    else => return error.BadRelocation,
                }
            }
            at += size;
        }
    }

    // Imports.
    var unresolved: usize = 0;
    for (p.imports) |imp| {
        const addr = resolver.resolve(resolver.context, imp.dll, imp.name, imp.ordinal) orelse blk: {
            if (strict) return error.UnresolvedImport;
            unresolved += 1;
            break :blk 0;
        };
        if (imp.iat_rva + 4 > p.size_of_image) return error.Truncated;
        std.mem.writeInt(u32, memory[imp.iat_rva..][0..4], addr, .little);
    }
    return .{ .pe = p, .base = base, .memory = memory[0..p.size_of_image], .unresolved = unresolved };
}

/// Resolves a mission DLL's imports of its sibling (the rules DLL imports
/// the script DLL's exports) from an already mapped image.
pub fn siblingExport(sibling: *const Image, dll: []const u8, name: ?[]const u8) ?u32 {
    const n = name orelse return null;
    _ = dll;
    return sibling.exportAddress(n);
}

/// True when `dll` names the mission's other DLL (anything that is not a
/// system library).
pub fn isMissionDll(dll: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(dll, ".dsl") or std.ascii.endsWithIgnoreCase(dll, ".drl");
}

const testing = std.testing;

test "relocations and imports on a hand-built image" {
    // Image base 0x10000000, one section at RVA 0x1000 holding a pointer
    // to itself (relocated) and an import slot.
    var b: [0x600]u8 = @splat(0);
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
    std.mem.writeInt(u32, b[opt + 28 ..][0..4], 0x1000_0000, .little);
    std.mem.writeInt(u32, b[opt + 56 ..][0..4], 0x2000, .little); // size of image
    std.mem.writeInt(u32, b[opt + 60 ..][0..4], 0x200, .little); // size of headers
    std.mem.writeInt(u32, b[opt + 92 ..][0..4], 16, .little);
    std.mem.writeInt(u32, b[opt + 104 ..][0..4], 0x1080, .little); // imports
    std.mem.writeInt(u32, b[opt + 136 ..][0..4], 0x1100, .little); // relocations
    std.mem.writeInt(u32, b[opt + 140 ..][0..4], 12, .little);
    const sec = opt + 224;
    @memcpy(b[sec..][0..5], ".text");
    std.mem.writeInt(u32, b[sec + 8 ..][0..4], 0x400, .little);
    std.mem.writeInt(u32, b[sec + 12 ..][0..4], 0x1000, .little);
    std.mem.writeInt(u32, b[sec + 16 ..][0..4], 0x400, .little);
    std.mem.writeInt(u32, b[sec + 20 ..][0..4], 0x200, .little);
    const f = 0x200; // = RVA 0x1000
    std.mem.writeInt(u32, b[f..][0..4], 0x1000_1010, .little); // absolute pointer
    // Import descriptor -> KERNEL32.dll!Sleep, IAT slot at RVA 0x10c0.
    std.mem.writeInt(u32, b[f + 0x80 ..][0..4], 0x10c0, .little);
    std.mem.writeInt(u32, b[f + 0x80 + 12 ..][0..4], 0x10d0, .little);
    std.mem.writeInt(u32, b[f + 0x80 + 16 ..][0..4], 0x10c0, .little);
    std.mem.writeInt(u32, b[f + 0xc0 ..][0..4], 0x10e0, .little);
    @memcpy(b[f + 0xd0 ..][0..12], "KERNEL32.dll");
    @memcpy(b[f + 0xe2 ..][0..5], "Sleep");
    // Relocation block for page 0x1000: one HIGHLOW at offset 0, padding.
    std.mem.writeInt(u32, b[f + 0x100 ..][0..4], 0x1000, .little);
    std.mem.writeInt(u32, b[f + 0x104 ..][0..4], 12, .little);
    std.mem.writeInt(u16, b[f + 0x108 ..][0..2], 0x3000, .little);

    const Ctx = struct {
        fn resolve(_: *anyopaque, dll: []const u8, name: ?[]const u8, _: u16) ?u32 {
            if (std.ascii.eqlIgnoreCase(dll, "KERNEL32.dll") and std.mem.eql(u8, name.?, "Sleep")) return 0x7700_1234;
            return null;
        }
    };
    var dummy: u8 = 0;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var mem: [0x2000]u8 = undefined;
    const img = try mapImage(arena.allocator(), &b, &mem, 0x2000_0000, .{ .context = &dummy, .resolve = Ctx.resolve }, true);
    try testing.expectEqual(@as(u32, 0x2000_1010), std.mem.readInt(u32, mem[0x1000..][0..4], .little));
    try testing.expectEqual(@as(u32, 0x7700_1234), std.mem.readInt(u32, mem[0x10c0..][0..4], .little));
    try testing.expectEqual(@as(usize, 0), img.unresolved);
}
