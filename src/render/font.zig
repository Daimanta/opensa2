//! The game's bitmap fonts (Sprites/FontFinal4_<size>.spr): a sprite whose
//! texture holds the glyphs, with two animations giving, per character
//! from the space upwards, its position in the texture (`<name>_uv`: x y)
//! and its width (`<name>_w`). The sprite line gives the glyph height.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const first_char = 32;
pub const glyph_count = 224;

pub const Glyph = struct { x: f32, y: f32, w: f32, page: u8 = 0 };

pub const Page = struct {
    /// Texture file stem, e.g. "FontFinal4_16a".
    texture: []const u8 = "",
    /// Size of the texture the glyph positions refer to.
    reference: [2]f32 = .{ 256, 256 },
};

pub const max_pages = 4;

pub const Font = struct {
    height: f32,
    pages: [max_pages]Page = @splat(.{}),
    page_count: usize = 0,
    glyphs: [glyph_count]Glyph = @splat(.{ .x = 0, .y = 0, .w = 0 }),

    pub fn glyph(self: *const Font, c: u8) ?Glyph {
        if (c < first_char) return null;
        const g = self.glyphs[c - first_char];
        return if (g.w > 0 or c == ' ') g else null;
    }

    /// Width of `text` in font pixels.
    /// `^` takes no room: it underlines the next character
    /// (ST3D_Font::mGetLineWidth, PrintSetString).
    pub fn width(self: *const Font, text: []const u8) f32 {
        var w: f32 = 0;
        for (text) |c| {
            if (c == '^') continue;
            if (self.glyph(c)) |g| w += g.w;
        }
        return w;
    }
};

/// Parses a font sprite table (strings point into `src`). Large sizes
/// spread the characters over several pages (textures `..a`, `..b`): each
/// page's animations continue the character sequence of the one before.
pub fn parse(src: []const u8) ?Font {
    var font: Font = .{ .height = 0 };
    var reference: [2]f32 = .{ 256, 256 };
    var section: enum { none, uv, w } = .none;
    var keyframes = false;
    // Characters of earlier pages, and of this page's animations so far.
    var page_start: usize = 0;
    var uv_count: usize = 0;
    var w_count: usize = 0;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "@referenceWidth=")) reference[0] = std.fmt.parseFloat(f32, line[16..]) catch 256;
        if (std.mem.startsWith(u8, line, "@referenceHeight=")) reference[1] = std.fmt.parseFloat(f32, line[17..]) catch 256;
        if (std.mem.startsWith(u8, line, "@animation ")) {
            const name = std.mem.trim(u8, line[11..], " \t");
            section = if (std.mem.endsWith(u8, name, "_uv")) .uv else if (std.mem.endsWith(u8, name, "_w")) .w else .none;
            keyframes = false;
            continue;
        }
        if (std.mem.startsWith(u8, line, "@keyframes")) {
            keyframes = true;
            continue;
        }
        // A page's sprite line: name, file, u, v, w, h, @anim=...
        if (line.len > 0 and line[0] != '#' and line[0] != '@' and std.mem.indexOf(u8, line, "@anim=") != null) {
            var it = std.mem.tokenizeAny(u8, line, " \t");
            _ = it.next(); // name
            const file = it.next() orelse return null;
            _ = it.next();
            _ = it.next();
            _ = it.next();
            const h = std.fmt.parseFloat(f32, it.next() orelse return null) catch return null;
            if (font.page_count < max_pages) {
                font.pages[font.page_count] = .{ .texture = file, .reference = reference };
                font.page_count += 1;
            }
            if (font.height == 0) font.height = h;
            page_start += uv_count;
            uv_count = 0;
            w_count = 0;
            section = .none;
            continue;
        }
        if (!keyframes or section == .none) continue;
        // "x y #c" or "w #c": numbers before the '#'.
        const body = line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len];
        var it = std.mem.tokenizeAny(u8, body, " \t");
        const a = it.next() orelse continue;
        const page: u8 = @intCast(@min(font.page_count, max_pages - 1));
        switch (section) {
            .uv => {
                const index = page_start + uv_count;
                uv_count += 1;
                if (index >= glyph_count) continue;
                font.glyphs[index].x = std.fmt.parseFloat(f32, a) catch continue;
                font.glyphs[index].y = std.fmt.parseFloat(f32, it.next() orelse continue) catch continue;
                font.glyphs[index].page = page;
            },
            .w => {
                const index = page_start + w_count;
                w_count += 1;
                if (index >= glyph_count) continue;
                font.glyphs[index].w = std.fmt.parseFloat(f32, a) catch continue;
            },
            .none => {},
        }
    }
    if (font.page_count == 0 or font.height <= 0) return null;
    return font;
}

test parse {
    const src =
        \\sprite_table
        \\@referenceWidth=128
        \\@referenceHeight=128
        \\@animation T_uv
        \\offset 3 0.0 step
        \\@keyframes
        \\0 0 # 
        \\5 0 #!
        \\9 0 #"
        \\@animation T_w
        \\w 3 0.0 step
        \\@keyframes
        \\5 # 
        \\4 #!
        \\6 #"
        \\# Name File U V W H
        \\page Tex 0 0 0 12 @anim=T_uv @anim=T_w
    ;
    const f = parse(src).?;
    try std.testing.expectEqualStrings("Tex", f.pages[0].texture);
    try std.testing.expectEqual(@as(f32, 12), f.height);
    try std.testing.expectEqual(@as(f32, 128), f.pages[0].reference[0]);
    try std.testing.expectEqual(Glyph{ .x = 5, .y = 0, .w = 4 }, f.glyph('!').?);
    // A second page continues the sequence on its own texture.
    const page2 =
        \\
        \\@referenceHeight=64
        \\@animation T2_uv
        \\@keyframes
        \\7 3 ##
        \\@animation T2_w
        \\@keyframes
        \\8 ##
        \\page2 Tex2 0 0 0 12 @anim=T2_uv @anim=T2_w
    ;
    const two = parse(src ++ page2).?;
    try std.testing.expectEqual(@as(usize, 2), two.page_count);
    try std.testing.expectEqual(Glyph{ .x = 7, .y = 3, .w = 8, .page = 1 }, two.glyph('#').?);
    try std.testing.expectEqual(@as(f32, 64), two.pages[1].reference[1]);
    try std.testing.expectEqual(@as(f32, 15), f.width(" !\""));
    try std.testing.expectEqual(@as(?Glyph, null), f.glyph('A'));
}
