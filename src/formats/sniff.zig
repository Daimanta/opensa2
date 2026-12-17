//! Identifies Armada II file formats from a file name and its first bytes.
//!
//! This is the starting point for `a2dump`: it says what each file *is*
//! before any real parser exists. Content wins over the extension when a file
//! carries a magic number, which is how we learned that the campaign's
//! `.dsl`/`.drl` "scripts" are actually Win32 DLLs.

const std = @import("std");

/// Bytes of the file start that `classify` looks at.
pub const head_len = 128;

pub const Kind = enum {
    /// Object definition: text key/value pairs with `#include`.
    odf,
    /// Engine tunables written as a C header (`RTS_CFG.h` and friends).
    cfg_header,
    tga,
    bmp,
    wav,
    /// RAD Game Tools Bink video.
    bink,
    /// Storm3D mesh: `Storm3D_SW` (Armada II) or `StarTrekDB` (older,
    /// Armada I era) magic, then a little-endian f32 format version.
    sod,
    /// Battlezone-style map/save, human-readable variant.
    bzn_text,
    /// Battlezone-style map/save, `BinaryMode = true` variant.
    bzn_binary,
    /// Windows PE image: the exe, DLLs, and the campaign mission scripts.
    pe_image,
    /// Microsoft program database (debug symbols).
    msvc_pdb,
    /// Linker map file produced by MSVC.
    msvc_map,
    /// 256-colour RGB palette.
    palette,
    /// Tech tree (`techtree/*.tt`).
    tech_tree,
    /// Sprite table (`Sprites/*.spr`).
    sprite_table,
    /// C-dialect script interpreted at runtime: AI plans (`.aip`),
    /// formations (`.frm`), `strategic_AI_config.txt`.
    c_script,
    /// Brace blocks: `Input.map`, `label.map`, `events.dat`.
    block_text,
    /// ODF-style `key = values` file: the GUI layout `.cfg`s in `misc/`.
    key_value,
    /// Some other text file (sprite defs, AI plans, tech trees, readmes...).
    text,
    unknown,

    pub fn describe(kind: Kind) []const u8 {
        return switch (kind) {
            .odf => "object definition (text)",
            .cfg_header => "engine config (C header)",
            .tga => "Targa image",
            .bmp => "Windows bitmap",
            .wav => "RIFF WAVE audio",
            .bink => "Bink video",
            .sod => "Storm3D mesh",
            .bzn_text => "BZN map (text)",
            .bzn_binary => "BZN map (binary)",
            .pe_image => "Win32 PE image",
            .msvc_pdb => "MSVC debug symbols",
            .msvc_map => "MSVC linker map",
            .palette => "RGB palette",
            .tech_tree => "tech tree",
            .sprite_table => "sprite table",
            .c_script => "AI/formation script (C)",
            .block_text => "brace-block text",
            .key_value => "key/value config",
            .text => "text",
            .unknown => "unknown binary",
        };
    }

    /// Roadmap phase in which the engine gets a real parser for this kind.
    /// `null` means it is not engine data (or is handled by a library).
    pub fn parserPhase(kind: Kind) ?u8 {
        return switch (kind) {
            .odf, .cfg_header, .tga, .bmp, .sod, .bzn_text, .bzn_binary, .palette => 1,
            .tech_tree, .sprite_table, .c_script, .block_text, .key_value => 1,
            .wav => 4,
            .bink => 4,
            .pe_image => 5,
            .msvc_map => 0,
            .msvc_pdb, .text, .unknown => null,
        };
    }
};

/// `name` is the file's base name; `head` is up to `head_len` bytes from the
/// start of the file (fewer for small files).
pub fn classify(name: []const u8, head: []const u8) Kind {
    var ext_buf: [16]u8 = undefined;
    const ext = lowerExtension(name, &ext_buf);

    // Magic numbers first.
    if (sodVersion(head) != null) return .sod;
    if (startsWith(head, "MZ")) return .pe_image;
    if (startsWith(head, "BIK") or startsWith(head, "KB2")) return .bink;
    if (head.len >= 12 and startsWith(head, "RIFF") and std.mem.eql(u8, head[8..12], "WAVE")) return .wav;
    if (startsWith(head, "Microsoft C/C++ ")) return .msvc_pdb;
    if (startsWith(head, "version [")) {
        return if (std.mem.indexOf(u8, head, "BinaryMode") != null and
            std.mem.indexOf(u8, head, "true") != null) .bzn_binary else .bzn_text;
    }
    // BMP: "BM" then a DIB header whose size is one of the known versions.
    // (Don't check the "reserved" bytes; the map thumbnails fill them.)
    if (head.len >= 18 and startsWith(head, "BM")) switch (std.mem.readInt(u32, head[14..18], .little)) {
        12, 40, 52, 56, 108, 124 => return .bmp,
        else => {},
    };

    // Formats without a magic number: trust the extension, sanity-checked.
    if (eql(ext, "tga") and looksLikeTga(head)) return .tga;
    if (eql(ext, "odf")) return .odf;
    if (eql(ext, "h")) return .cfg_header;
    if (eql(ext, "pal")) return .palette;
    if (eql(ext, "map") and std.mem.indexOf(u8, head, "Timestamp is ") != null) return .msvc_map;

    // Text formats, identified by name.
    if (eql(ext, "tt")) return .tech_tree;
    if (eql(ext, "spr")) return .sprite_table;
    if (eql(ext, "aip") or eql(ext, "frm") or std.ascii.eqlIgnoreCase(name, "strategic_AI_config.txt")) return .c_script;
    if (std.ascii.eqlIgnoreCase(name, "input.map") or std.ascii.eqlIgnoreCase(name, "label.map") or
        std.ascii.eqlIgnoreCase(name, "events.dat")) return .block_text;
    if (eql(ext, "cfg") and std.ascii.startsWithIgnoreCase(name, "gui_")) return .key_value;

    return if (isMostlyText(head)) .text else .unknown;
}

pub const SodMagic = enum { storm3d_sw, star_trek_db };

pub const SodVersion = struct {
    magic: SodMagic,
    version: f32,
};

/// Magic and format version of a SOD mesh, or null if `head` is not one.
pub fn sodVersion(head: []const u8) ?SodVersion {
    if (head.len < 14) return null;
    const magic: SodMagic = if (startsWith(head, "Storm3D_SW"))
        .storm3d_sw
    else if (startsWith(head, "StarTrekDB"))
        .star_trek_db
    else
        return null;
    const bits = std.mem.readInt(u32, head[10..14], .little);
    return .{ .magic = magic, .version = @bitCast(bits) };
}

/// Lowercased extension without the dot, or "" if there is none (or it is
/// longer than `buf`).
pub fn lowerExtension(name: []const u8, buf: []u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    const ext = name[dot + 1 ..];
    if (ext.len > buf.len) return "";
    return std.ascii.lowerString(buf[0..ext.len], ext);
}

fn looksLikeTga(head: []const u8) bool {
    if (head.len < 18) return false;
    const colour_map_type = head[1];
    const image_type = head[2];
    const type_ok = switch (image_type) {
        1, 2, 3, 9, 10, 11 => true,
        else => false,
    };
    return colour_map_type <= 1 and type_ok;
}

fn isMostlyText(head: []const u8) bool {
    if (head.len == 0) return true;
    var printable: usize = 0;
    for (head) |c| {
        if (c == 0) return false;
        if (c == '\t' or c == '\n' or c == '\r' or (c >= 0x20 and c < 0x7f) or c >= 0x80) printable += 1;
    }
    return printable * 100 >= head.len * 95;
}

fn startsWith(haystack: []const u8, needle: []const u8) bool {
    return std.mem.startsWith(u8, haystack, needle);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const testing = std.testing;

test "magic numbers beat extensions" {
    try testing.expectEqual(Kind.pe_image, classify("a2_borg01S.dsl", "MZ\x90\x00\x03\x00"));
    try testing.expectEqual(Kind.sod, classify("fgalaxy.SOD", "Storm3D_SW=\n\xf7?"));
    try testing.expectEqual(Kind.bink, classify("Intro.bik", "BIKi\x00\x00"));
    try testing.expectEqual(Kind.wav, classify("x.wav", "RIFF\x24\x08\x00\x00WAVEfmt "));
}

test "sod magic and version" {
    const v = sodVersion("StarTrekDB\x33\x33\xb3\x3f\x01\x00").?;
    try testing.expectEqual(SodMagic.star_trek_db, v.magic);
    try testing.expectApproxEqAbs(@as(f32, 1.4), v.version, 0.0001);
    try testing.expectEqual(Kind.sod, classify("Mcomet.SOD", "StarTrekDB\x9a\x99\x99\x3f\x05\x00"));
}

test "bmp with junk in the reserved bytes" {
    const head = "BM6,\x01\x00\xfd\x77\x08\x00\x36\x00\x00\x00\x28\x00\x00\x00";
    try testing.expectEqual(Kind.bmp, classify("mp02esss.bmp", head));
}

test "bzn text vs binary" {
    try testing.expectEqual(Kind.bzn_binary, classify("m.bzn", "version [1] =\r\n2172\r\nBinaryMode [1] =\r\ntrue\r\n"));
    try testing.expectEqual(Kind.bzn_text, classify("m.bzn", "version [1] =\r\n2172\r\nBinaryMode [1] =\r\nfalse\r\n"));
}

test "extension-only formats" {
    try testing.expectEqual(Kind.odf, classify("fdefiant.ODF", "#include \"const.odf\"\r\n"));
    try testing.expectEqual(Kind.cfg_header, classify("RTS_CFG.h", "// RTS_CFG.h\r\n"));
    try testing.expectEqual(Kind.msvc_map, classify("armada2.map", " Armada2\r\n\r\n Timestamp is 3c4c76bd"));
    try testing.expectEqual(Kind.block_text, classify("Input.map", "# keys\r\ncontrol {\r\n"));
    try testing.expectEqual(Kind.tech_tree, classify("tech1.tt", "// Base Tech Tree\r\n"));
    try testing.expectEqual(Kind.sprite_table, classify("asteroid.spr", "sprite_table\r\n"));
    try testing.expectEqual(Kind.c_script, classify("Column.frm", "//\r\n"));
    try testing.expectEqual(Kind.key_value, classify("gui_fed.cfg", "//\r\n"));
    try testing.expectEqual(Kind.text, classify("gamespy.cfg", "master.gamespy.com\r\n"));
    const tga_head = [_]u8{ 0, 0, 2 } ++ @as([15]u8, @splat(0));
    try testing.expectEqual(Kind.tga, classify("hull.TGA", &tga_head));
}

test "lowerExtension" {
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("sod", lowerExtension("Fed.SOD", &buf));
    try testing.expectEqualStrings("", lowerExtension("README", &buf));
    try testing.expectEqualStrings("xz", lowerExtension("zig.tar.xz", &buf));
}
