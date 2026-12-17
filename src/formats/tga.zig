//! Truevision TGA decoder.
//!
//! The shipped textures are all uncompressed true-colour (type 2), 24- or
//! 32-bit, bottom-up or top-down. RLE (types 9-11), colour-mapped and
//! greyscale images are supported too, for mods.

const std = @import("std");
const Allocator = std.mem.Allocator;
const image = @import("image.zig");
pub const Image = image.Image;
pub const DecodeError = image.DecodeError;

pub const Header = struct {
    id_length: u8,
    colour_map_type: u8,
    image_type: u8,
    colour_map_first: u16,
    colour_map_length: u16,
    colour_map_bits: u8,
    width: u16,
    height: u16,
    bits_per_pixel: u8,
    alpha_bits: u4,
    top_down: bool,
    right_to_left: bool,

    pub fn parse(bytes: []const u8) DecodeError!Header {
        if (bytes.len < 18) return error.Truncated;
        const desc = bytes[17];
        return .{
            .id_length = bytes[0],
            .colour_map_type = bytes[1],
            .image_type = bytes[2],
            .colour_map_first = std.mem.readInt(u16, bytes[3..5], .little),
            .colour_map_length = std.mem.readInt(u16, bytes[5..7], .little),
            .colour_map_bits = bytes[7],
            .width = std.mem.readInt(u16, bytes[12..14], .little),
            .height = std.mem.readInt(u16, bytes[14..16], .little),
            .bits_per_pixel = bytes[16],
            .alpha_bits = @truncate(desc & 0x0f),
            .top_down = desc & 0x20 != 0,
            .right_to_left = desc & 0x10 != 0,
        };
    }
};

pub fn decode(gpa: Allocator, bytes: []const u8) DecodeError!Image {
    const h = try Header.parse(bytes);
    if (h.width == 0 or h.height == 0) return error.InvalidHeader;
    if (h.width > image.max_dimension or h.height > image.max_dimension) return error.TooLarge;

    const rle = switch (h.image_type) {
        1, 2, 3 => false,
        9, 10, 11 => true,
        else => return error.Unsupported,
    };
    const base_type = h.image_type & 0x7;

    var pos: usize = 18 + @as(usize, h.id_length);
    // Colour map. A type-0 header may still carry stale colour-map fields
    // (metal.tga does); they only matter when a map is present.
    var palette: []const u8 = &.{};
    var palette_bytes_per_entry: usize = 0;
    if (h.colour_map_type == 1) {
        palette_bytes_per_entry = (@as(usize, h.colour_map_bits) + 7) / 8;
        const len = palette_bytes_per_entry * h.colour_map_length;
        if (pos + len > bytes.len) return error.Truncated;
        palette = bytes[pos .. pos + len];
        pos += len;
    }
    if (base_type == 1 and palette.len == 0) return error.InvalidHeader;

    const bpp: usize = switch (h.bits_per_pixel) {
        8, 15, 16, 24, 32 => (@as(usize, h.bits_per_pixel) + 7) / 8,
        else => return error.Unsupported,
    };

    const count = @as(usize, h.width) * h.height;
    const out = try gpa.alloc(u8, count * 4);
    errdefer gpa.free(out);
    const has_alpha = h.alpha_bits > 0 or (base_type == 1 and h.colour_map_bits == 32);

    const ctx: PixelContext = .{
        .base_type = base_type,
        .bpp = bpp,
        .bits = h.bits_per_pixel,
        .alpha = has_alpha,
        .palette = palette,
        .palette_entry = palette_bytes_per_entry,
        .palette_bits = h.colour_map_bits,
        .palette_first = h.colour_map_first,
    };

    // Decode in file order, then place rows.
    var i: usize = 0;
    var data = bytes[pos..];
    if (!rle) {
        if (data.len < count * bpp) return error.Truncated;
        while (i < count) : (i += 1) try place(out, h, i, ctx.convert(data[i * bpp ..][0..bpp]));
    } else {
        var p: usize = 0;
        while (i < count) {
            if (p >= data.len) return error.Truncated;
            const packet = data[p];
            p += 1;
            const n = @as(usize, packet & 0x7f) + 1;
            if (i + n > count) return error.InvalidHeader;
            if (packet & 0x80 != 0) {
                if (p + bpp > data.len) return error.Truncated;
                const px = ctx.convert(data[p..][0..bpp]);
                p += bpp;
                for (0..n) |_| {
                    try place(out, h, i, px);
                    i += 1;
                }
            } else {
                if (p + n * bpp > data.len) return error.Truncated;
                for (0..n) |_| {
                    try place(out, h, i, ctx.convert(data[p..][0..bpp]));
                    p += bpp;
                    i += 1;
                }
            }
        }
        data = data[p..];
    }
    return .{ .width = h.width, .height = h.height, .pixels = out, .has_alpha = has_alpha };
}

fn place(out: []u8, h: Header, i: usize, px: [4]u8) DecodeError!void {
    const w: usize = h.width;
    var x = i % w;
    var y = i / w;
    if (!h.top_down) y = h.height - 1 - y;
    if (h.right_to_left) x = w - 1 - x;
    out[(y * w + x) * 4 ..][0..4].* = px;
}

const PixelContext = struct {
    base_type: u8,
    bpp: usize,
    bits: u8,
    alpha: bool,
    palette: []const u8,
    palette_entry: usize,
    palette_bits: u8,
    palette_first: u16,

    fn convert(c: PixelContext, src: []const u8) [4]u8 {
        return switch (c.base_type) {
            3 => .{ src[0], src[0], src[0], if (c.bpp == 2 and c.alpha) src[1] else 255 },
            1 => blk: {
                var index: usize = src[0];
                if (c.bpp == 2) index = std.mem.readInt(u16, src[0..2], .little);
                index -|= c.palette_first;
                const start = index * c.palette_entry;
                if (start + c.palette_entry > c.palette.len) break :blk .{ 0, 0, 0, 255 };
                break :blk colour(c.palette[start..][0..c.palette_entry], c.palette_bits, c.alpha);
            },
            else => colour(src, c.bits, c.alpha),
        };
    }
};

/// BGR(A) or 5-5-5(-1) little-endian to RGBA.
fn colour(src: []const u8, bits: u8, alpha: bool) [4]u8 {
    switch (bits) {
        15, 16 => {
            const v = std.mem.readInt(u16, src[0..2], .little);
            const r: u8 = @truncate((v >> 10) & 0x1f);
            const g: u8 = @truncate((v >> 5) & 0x1f);
            const b: u8 = @truncate(v & 0x1f);
            const a: u8 = if (bits == 16 and alpha) (if (v & 0x8000 != 0) 255 else 0) else 255;
            return .{ r << 3 | r >> 2, g << 3 | g >> 2, b << 3 | b >> 2, a };
        },
        24 => return .{ src[2], src[1], src[0], 255 },
        32 => return .{ src[2], src[1], src[0], if (alpha) src[3] else 255 },
        else => return .{ 0, 0, 0, 255 },
    }
}

const testing = std.testing;

fn header(image_type: u8, w: u16, h: u16, bpp: u8, desc: u8) [18]u8 {
    var hdr: [18]u8 = @splat(0);
    hdr[2] = image_type;
    std.mem.writeInt(u16, hdr[12..14], w, .little);
    std.mem.writeInt(u16, hdr[14..16], h, .little);
    hdr[16] = bpp;
    hdr[17] = desc;
    return hdr;
}

test "uncompressed 24-bit bottom-up" {
    // 2x2: file order is bottom row first. BGR.
    const bytes = header(2, 2, 2, 24, 0) ++ [_]u8{
        255, 0, 0, 0, 255, 0, // bottom: blue, green
        0, 0, 255, 255, 255, 255, // top: red, white
    };
    var img = try decode(testing.allocator, &bytes);
    defer img.deinit(testing.allocator);
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, img.pixel(0, 0));
    try testing.expectEqual([4]u8{ 255, 255, 255, 255 }, img.pixel(1, 0));
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, img.pixel(0, 1));
    try testing.expect(!img.has_alpha);
}

test "32-bit top-down with alpha, and zero alpha bits" {
    const with_alpha = header(2, 1, 2, 32, 0x28) ++ [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var a = try decode(testing.allocator, &with_alpha);
    defer a.deinit(testing.allocator);
    try testing.expectEqual([4]u8{ 3, 2, 1, 4 }, a.pixel(0, 0));
    try testing.expect(a.has_alpha);

    const no_alpha = header(2, 1, 1, 32, 0x00) ++ [_]u8{ 1, 2, 3, 0 };
    var b = try decode(testing.allocator, &no_alpha);
    defer b.deinit(testing.allocator);
    try testing.expectEqual([4]u8{ 3, 2, 1, 255 }, b.pixel(0, 0));
}

test "RLE" {
    // 3x1 top-down: run of 2 red, then 1 raw blue.
    const bytes = header(10, 3, 1, 24, 0x20) ++ [_]u8{ 0x81, 0, 0, 255, 0x00, 255, 0, 0 };
    var img = try decode(testing.allocator, &bytes);
    defer img.deinit(testing.allocator);
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, img.pixel(1, 0));
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, img.pixel(2, 0));
}

test "errors" {
    try testing.expectError(error.Truncated, decode(testing.allocator, &(header(2, 4, 4, 24, 0) ++ [_]u8{ 0, 0, 0 })));
    try testing.expectError(error.Unsupported, decode(testing.allocator, &header(2, 1, 1, 12, 0)));
    try testing.expectError(error.InvalidHeader, decode(testing.allocator, &header(2, 0, 1, 24, 0)));
}
