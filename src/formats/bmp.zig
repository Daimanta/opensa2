//! Windows BMP decoder: uncompressed 1/4/8/24/32-bit, bottom-up or
//! top-down. The shipped files are all 24- or 32-bit uncompressed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const image = @import("image.zig");
pub const Image = image.Image;
pub const DecodeError = image.DecodeError;

pub fn decode(gpa: Allocator, bytes: []const u8) DecodeError!Image {
    if (bytes.len < 26 or bytes[0] != 'B' or bytes[1] != 'M') return error.InvalidHeader;
    const data_offset = std.mem.readInt(u32, bytes[10..14], .little);
    const header_size = std.mem.readInt(u32, bytes[14..18], .little);

    var width: i32 = undefined;
    var height: i32 = undefined;
    var bpp: u16 = undefined;
    var compression: u32 = 0;
    var palette_count: u32 = 0;
    var palette_entry: usize = 4;
    if (header_size == 12) {
        width = std.mem.readInt(i16, bytes[18..20], .little);
        height = std.mem.readInt(i16, bytes[20..22], .little);
        bpp = std.mem.readInt(u16, bytes[24..26], .little);
        palette_entry = 3;
    } else if (header_size >= 40) {
        if (bytes.len < 54) return error.Truncated;
        width = std.mem.readInt(i32, bytes[18..22], .little);
        height = std.mem.readInt(i32, bytes[22..26], .little);
        bpp = std.mem.readInt(u16, bytes[28..30], .little);
        compression = std.mem.readInt(u32, bytes[30..34], .little);
        palette_count = std.mem.readInt(u32, bytes[46..50], .little);
    } else return error.InvalidHeader;

    if (compression != 0) return error.Unsupported;
    if (width <= 0 or height == 0) return error.InvalidHeader;
    const top_down = height < 0;
    const w: usize = @intCast(width);
    const h: usize = @abs(height);
    if (w > image.max_dimension or h > image.max_dimension) return error.TooLarge;

    var palette: []const u8 = &.{};
    if (bpp <= 8) {
        if (palette_count == 0) palette_count = @as(u32, 1) << @intCast(bpp);
        const start = 14 + header_size;
        const len = palette_count * palette_entry;
        if (start + len > bytes.len) return error.Truncated;
        palette = bytes[start .. start + len];
    }
    switch (bpp) {
        1, 4, 8, 24, 32 => {},
        else => return error.Unsupported,
    }

    const stride = ((w * bpp + 31) / 32) * 4;
    if (data_offset > bytes.len or bytes.len - data_offset < stride * h) return error.Truncated;
    const pixels = bytes[data_offset..];

    const out = try gpa.alloc(u8, w * h * 4);
    errdefer gpa.free(out);
    for (0..h) |row| {
        const src = pixels[row * stride ..][0..stride];
        const y = if (top_down) row else h - 1 - row;
        for (0..w) |x| {
            const dst = out[(y * w + x) * 4 ..][0..4];
            switch (bpp) {
                24 => dst.* = .{ src[x * 3 + 2], src[x * 3 + 1], src[x * 3], 255 },
                // BI_RGB 32-bit: the fourth byte is unused, per the spec.
                32 => dst.* = .{ src[x * 4 + 2], src[x * 4 + 1], src[x * 4], 255 },
                else => {
                    const per_byte = 8 / bpp;
                    const byte = src[x / per_byte];
                    const shift: u3 = @intCast(8 - bpp * (x % per_byte + 1));
                    const mask: u8 = @intCast((@as(u16, 1) << @intCast(bpp)) - 1);
                    const index: usize = (byte >> shift) & mask;
                    if ((index + 1) * palette_entry > palette.len) {
                        dst.* = .{ 0, 0, 0, 255 };
                    } else {
                        const e = palette[index * palette_entry ..];
                        dst.* = .{ e[2], e[1], e[0], 255 };
                    }
                },
            }
        }
    }
    return .{ .width = @intCast(w), .height = @intCast(h), .pixels = out, .has_alpha = false };
}

const testing = std.testing;

fn makeBmp(comptime w: u32, comptime h: i32, comptime bpp: u16, pixel_data: []const u8) ![]u8 {
    const size = 54 + pixel_data.len;
    const buf = try testing.allocator.alloc(u8, size);
    @memset(buf[0..54], 0);
    buf[0] = 'B';
    buf[1] = 'M';
    std.mem.writeInt(u32, buf[2..6], @intCast(size), .little);
    std.mem.writeInt(u32, buf[10..14], 54, .little);
    std.mem.writeInt(u32, buf[14..18], 40, .little);
    std.mem.writeInt(i32, buf[18..22], w, .little);
    std.mem.writeInt(i32, buf[22..26], h, .little);
    std.mem.writeInt(u16, buf[26..28], 1, .little);
    std.mem.writeInt(u16, buf[28..30], bpp, .little);
    @memcpy(buf[54..], pixel_data);
    return buf;
}

test "24-bit bottom-up with row padding" {
    // 1x2: each row is 3 bytes + 1 padding. Bottom row first: blue, then red.
    const bytes = try makeBmp(1, 2, 24, &.{ 255, 0, 0, 0, 0, 0, 255, 0 });
    defer testing.allocator.free(bytes);
    var img = try decode(testing.allocator, bytes);
    defer img.deinit(testing.allocator);
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, img.pixel(0, 0));
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, img.pixel(0, 1));
}

test "32-bit top-down" {
    const bytes = try makeBmp(2, -1, 32, &.{ 1, 2, 3, 99, 4, 5, 6, 99 });
    defer testing.allocator.free(bytes);
    var img = try decode(testing.allocator, bytes);
    defer img.deinit(testing.allocator);
    try testing.expectEqual([4]u8{ 6, 5, 4, 255 }, img.pixel(1, 0));
}

test "truncated" {
    const bytes = try makeBmp(4, 4, 24, &.{ 1, 2, 3 });
    defer testing.allocator.free(bytes);
    try testing.expectError(error.Truncated, decode(testing.allocator, bytes));
}
