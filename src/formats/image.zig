//! Decoded image shared by the TGA and BMP decoders.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// 8-bit RGBA, rows top to bottom.
pub const Image = struct {
    width: u32,
    height: u32,
    pixels: []u8,
    /// The source carried a meaningful alpha channel. 32-bit files that
    /// declare zero alpha bits get alpha forced to 255 and this false.
    has_alpha: bool,

    pub fn deinit(self: *Image, gpa: Allocator) void {
        gpa.free(self.pixels);
        self.* = undefined;
    }

    pub fn pixel(self: *const Image, x: u32, y: u32) [4]u8 {
        const i = (@as(usize, y) * self.width + x) * 4;
        return self.pixels[i..][0..4].*;
    }
};

pub const DecodeError = error{
    Truncated,
    Unsupported,
    InvalidHeader,
    TooLarge,
} || Allocator.Error;

/// Refuse absurd dimensions before allocating.
pub const max_dimension = 16384;
