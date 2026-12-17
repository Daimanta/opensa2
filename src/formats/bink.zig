//! Bink container (.bik): the header, the frame index and each frame's
//! audio and video packets. All numbers little-endian.
//!
//!   0  "BIK" + codec revision ('b', 'd', 'f', 'g', 'h', 'i')
//!   4  file size less 8
//!   8  frames
//!  12  largest frame in bytes
//!  16  frames (again)
//!  20  width, 24 height
//!  28  frame rate as dividend / divider (32)
//!  36  video flags (bit 20 alpha plane, bit 17 grayscale, bits 28-31
//!      scaling)
//!  40  audio tracks; then per track three arrays: u32 (unknown,
//!      channels), u32 (sample rate, flags), u32 track id
//!  then frames + 1 u32 offsets (bit 0: keyframe; the last is the file
//!  size). A frame holds, per audio track, a u32 size and that many
//!  bytes, then the video packet.

const std = @import("std");

pub const Error = error{ NotBink, Truncated, BadIndex };

pub const Flags = packed struct(u32) {
    _0: u17 = 0,
    grayscale: bool = false,
    _18: u2 = 0,
    alpha: bool = false,
    _21: u7 = 0,
    scaling: u4 = 0,
};

pub const AudioTrack = struct { sample_rate: u16, flags: u16, id: u32 };

pub const Bink = struct {
    data: []const u8,
    revision: u8,
    frames: u32,
    largest_frame: u32,
    width: u32,
    height: u32,
    fps_dividend: u32,
    fps_divider: u32,
    flags: Flags,
    audio: []const AudioTrack,
    /// frames + 1 entries, keyframe bit kept.
    index: []const u32,

    pub fn fps(self: Bink) f64 {
        if (self.fps_divider == 0) return 0;
        return @as(f64, @floatFromInt(self.fps_dividend)) / @as(f64, @floatFromInt(self.fps_divider));
    }

    pub fn isKeyframe(self: Bink, n: u32) bool {
        return self.index[n] & 1 != 0;
    }

    /// The whole packet of frame `n` (audio and video).
    pub fn packet(self: Bink, n: u32) Error![]const u8 {
        const start = self.index[n] & ~@as(u32, 1);
        const end = self.index[n + 1] & ~@as(u32, 1);
        if (end < start or end > self.data.len) return error.BadIndex;
        return self.data[start..end];
    }

    /// The video part of frame `n`, after its audio packets.
    pub fn video(self: Bink, n: u32) Error![]const u8 {
        var p = try self.packet(n);
        for (self.audio) |_| {
            if (p.len < 4) return error.Truncated;
            const size = std.mem.readInt(u32, p[0..4], .little);
            if (size > p.len - 4) return error.Truncated;
            p = p[4 + size ..];
        }
        return p;
    }
};

fn u32At(data: []const u8, at: usize) Error!u32 {
    if (at + 4 > data.len) return error.Truncated;
    return std.mem.readInt(u32, data[at..][0..4], .little);
}

/// Reads the header and index; `audio` and `index` point into `data` or
/// `arena`.
pub fn parse(arena: std.mem.Allocator, data: []const u8) (Error || std.mem.Allocator.Error)!Bink {
    if (data.len < 44 or !std.mem.eql(u8, data[0..3], "BIK")) return error.NotBink;
    const frames = try u32At(data, 8);
    const tracks = try u32At(data, 40);
    if (tracks > 256) return error.BadIndex;
    const audio = try arena.alloc(AudioTrack, tracks);
    var at: usize = 44 + 4 * tracks; // skip (unknown, channels)
    for (audio, 0..) |*a, i| {
        const v = try u32At(data, at + 4 * i);
        a.* = .{ .sample_rate = @truncate(v), .flags = @truncate(v >> 16), .id = try u32At(data, at + 4 * tracks + 4 * i) };
    }
    at += 8 * tracks;
    if (frames > (data.len - @min(at, data.len)) / 4) return error.BadIndex;
    const index = try arena.alloc(u32, frames + 1);
    for (index, 0..) |*o, i| o.* = try u32At(data, at + 4 * i);
    for (index[0..frames], index[1..]) |a, b| if ((b & ~@as(u32, 1)) < (a & ~@as(u32, 1))) return error.BadIndex;
    return .{
        .data = data,
        .revision = data[3],
        .frames = frames,
        .largest_frame = try u32At(data, 12),
        .width = try u32At(data, 20),
        .height = try u32At(data, 24),
        .fps_dividend = try u32At(data, 28),
        .fps_divider = try u32At(data, 32),
        .flags = @bitCast(try u32At(data, 36)),
        .audio = audio,
        .index = index,
    };
}

const testing = std.testing;

/// A two-frame file with one audio track, built by hand.
fn sample(buf: []u8) []u8 {
    @memset(buf, 0);
    @memcpy(buf[0..4], "BIKi");
    const put = struct {
        fn f(b: []u8, at: usize, v: u32) void {
            std.mem.writeInt(u32, b[at..][0..4], v, .little);
        }
    }.f;
    put(buf, 8, 2);
    put(buf, 20, 64);
    put(buf, 24, 32);
    put(buf, 28, 30);
    put(buf, 32, 1);
    put(buf, 36, 1 << 20);
    put(buf, 40, 1);
    put(buf, 48, 22050 | (0x2000 << 16));
    put(buf, 52, 7);
    // Index at 56: three entries; frames at 68 and 80.
    put(buf, 56, 68 | 1);
    put(buf, 60, 80);
    put(buf, 64, 92);
    // Frame 0: audio of 4 bytes, then 4 bytes of video.
    put(buf, 68, 4);
    @memcpy(buf[76..80], "VID0");
    // Frame 1: no audio, 8 bytes of video.
    put(buf, 80, 0);
    @memcpy(buf[84..92], "VIDEO-01");
    put(buf, 4, 92 - 8);
    return buf[0..92];
}

test "bink container: header, index, packets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [92]u8 = undefined;
    const b = try parse(arena.allocator(), sample(&buf));
    try testing.expectEqual(@as(u8, 'i'), b.revision);
    try testing.expectEqual(@as(u32, 2), b.frames);
    try testing.expectEqual(@as(u32, 64), b.width);
    try testing.expectEqual(@as(f64, 30), b.fps());
    try testing.expect(b.flags.alpha and !b.flags.grayscale);
    try testing.expectEqual(@as(u16, 22050), b.audio[0].sample_rate);
    try testing.expectEqual(@as(u32, 7), b.audio[0].id);
    try testing.expect(b.isKeyframe(0) and !b.isKeyframe(1));
    try testing.expectEqualStrings("VID0", try b.video(0));
    try testing.expectEqualStrings("VIDEO-01", try b.video(1));
    try testing.expectError(error.NotBink, parse(arena.allocator(), "nope"));
}
