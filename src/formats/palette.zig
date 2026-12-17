//! 256-colour palettes: `.pal` (768 bytes of RGB) and Adobe `.act`
//! (768 bytes, optionally followed by a 4-byte count/transparency trailer).

const std = @import("std");

pub const Palette = struct {
    colours: [256][3]u8,
    /// Number of meaningful entries (256 unless an .act trailer says less).
    count: u16 = 256,
};

pub const Error = error{InvalidSize};

pub fn decode(bytes: []const u8) Error!Palette {
    if (bytes.len != 768 and bytes.len != 772) return error.InvalidSize;
    var p: Palette = .{ .colours = undefined };
    for (&p.colours, 0..) |*c, i| c.* = bytes[i * 3 ..][0..3].*;
    if (bytes.len == 772) {
        const n = std.mem.readInt(u16, bytes[768..770], .big);
        if (n > 0 and n <= 256) p.count = n;
    }
    return p;
}

test "decode" {
    var bytes: [772]u8 = @splat(0);
    bytes[3] = 0x1e;
    std.mem.writeInt(u16, bytes[768..770], 16, .big);
    const p = try decode(&bytes);
    try std.testing.expectEqual([3]u8{ 0x1e, 0, 0 }, p.colours[1]);
    try std.testing.expectEqual(@as(u16, 16), p.count);
    try std.testing.expectError(error.InvalidSize, decode(bytes[0..100]));
}
