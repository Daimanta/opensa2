//! What mission scripts load from the install: sound lengths (an audio
//! message holds its script until it has played), objective texts and the
//! localized string table.

const std = @import("std");
const files = @import("../files.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const strings = @import("strings.zig");
const textures = @import("../assets/textures.zig");

pub const Assets = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    install: Io.Dir,
    /// Lowercased WAV name -> path under sounds/.
    sounds: std.StringHashMapUnmanaged([]const u8) = .empty,
    sounds_dir: ?Io.Dir = null,
    strings: strings.Table = .{},

    pub fn init(gpa: Allocator, io: Io, install: Io.Dir) !*Assets {
        const self = try gpa.create(Assets);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .install = install };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        if (files.openDir(io, install, "sounds")) |dir| {
            self.sounds_dir = dir;
            var walker = try dir.walk(gpa);
            defer walker.deinit();
            while (try walker.next(io)) |entry| {
                if (entry.kind != .file or !std.ascii.endsWithIgnoreCase(entry.basename, ".wav")) continue;
                try self.sounds.put(a, try std.ascii.allocLowerString(a, entry.basename), try a.dupe(u8, entry.path));
            }
        } else |_| {}
        if (install.readFileAlloc(io, "Dynamic_Localized_Strings.h", a, .limited(16 * 1024 * 1024))) |src| {
            self.strings = try strings.parse(a, src);
        } else |_| {}
        return self;
    }

    pub fn deinit(self: *Assets) void {
        if (self.sounds_dir) |d| d.close(self.io);
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    /// Length of a WAV under sounds/ (by file name), from its header.
    pub fn soundSeconds(self: *Assets, name: []const u8) ?f32 {
        const dir = self.sounds_dir orelse return null;
        var buf: [256]u8 = undefined;
        if (name.len > buf.len) return null;
        const path = self.sounds.get(std.ascii.lowerString(&buf, name)) orelse return null;
        var file = dir.openFile(self.io, path, .{}) catch return null;
        defer file.close(self.io);
        var head: [256]u8 = undefined;
        const n = file.readPositionalAll(self.io, &head, 0) catch return null;
        const size = (file.stat(self.io) catch return null).size;
        return wavSeconds(head[0..n], size);
    }

    /// How long a Bink movie (animations/<name>) lasts, from its header
    /// (frames / frame rate); null if there is none.
    pub fn movieSeconds(self: *Assets, name: []const u8) ?f32 {
        var dir = files.openDir(self.io, self.install, "animations") catch return null;
        defer dir.close(self.io);
        var file = dir.openFile(self.io, name, .{}) catch blk: {
            var it = dir.iterate();
            while (it.next(self.io) catch return null) |entry| {
                if (std.ascii.eqlIgnoreCase(entry.name, name)) break :blk dir.openFile(self.io, entry.name, .{}) catch return null;
            }
            return null;
        };
        defer file.close(self.io);
        var head: [36]u8 = undefined;
        const n = file.readPositionalAll(self.io, &head, 0) catch return null;
        return bikSeconds(head[0..n]);
    }

    /// An AIP file (AI/AIPs/<name>), in `arena`.
    pub fn aip(self: *Assets, arena: Allocator, name: []const u8) ?[]const u8 {
        var ai_dir = files.openDir(self.io, self.install, "AI") catch return null;
        defer ai_dir.close(self.io);
        var dir = files.openDir(self.io, ai_dir, "AIPs") catch return null;
        defer dir.close(self.io);
        return files.read(self.io, dir, arena, name, .limited(1024 * 1024)) catch null;
    }

    /// An objectives text (objectives/<name>), in `arena`.
    pub fn objectives(self: *Assets, arena: Allocator, name: []const u8) ?[]const u8 {
        var dir = files.openDir(self.io, self.install, "objectives") catch return null;
        defer dir.close(self.io);
        return files.read(self.io, dir, arena, name, .limited(1024 * 1024)) catch null;
    }
};

/// Seconds a Bink file lasts, from its first 36 bytes (frames at 8, frame
/// rate as dividend / divider at 28 and 32).
pub fn bikSeconds(head: []const u8) ?f32 {
    if (head.len < 36 or !std.mem.eql(u8, head[0..3], "BIK")) return null;
    const frames = std.mem.readInt(u32, head[8..12], .little);
    const dividend = std.mem.readInt(u32, head[28..32], .little);
    const divider = std.mem.readInt(u32, head[32..36], .little);
    if (dividend == 0 or divider == 0) return null;
    return @floatCast(@as(f64, @floatFromInt(frames)) * @as(f64, @floatFromInt(divider)) / @as(f64, @floatFromInt(dividend)));
}

test "bink length from its header" {
    var head: [36]u8 = @splat(0);
    @memcpy(head[0..4], "BIKi");
    std.mem.writeInt(u32, head[8..12], 150, .little);
    std.mem.writeInt(u32, head[28..32], 15, .little);
    std.mem.writeInt(u32, head[32..36], 1, .little);
    try std.testing.expectApproxEqAbs(@as(f32, 10), bikSeconds(&head).?, 1e-4);
    try std.testing.expect(bikSeconds(head[0..20]) == null);
}

/// Seconds of PCM audio in a WAV, from its first bytes (`head`: the fmt
/// chunk and the data chunk's header) and the file's size.
pub fn wavSeconds(head: []const u8, file_size: u64) ?f32 {
    if (head.len < 12 or !std.mem.eql(u8, head[0..4], "RIFF") or !std.mem.eql(u8, head[8..12], "WAVE")) return null;
    var pos: usize = 12;
    var byte_rate: u32 = 0;
    while (pos + 8 <= head.len) {
        const id = head[pos..][0..4];
        const size = std.mem.readInt(u32, head[pos + 4 ..][0..4], .little);
        if (std.mem.eql(u8, id, "fmt ") and pos + 20 <= head.len) byte_rate = std.mem.readInt(u32, head[pos + 16 ..][0..4], .little);
        if (std.mem.eql(u8, id, "data")) {
            if (byte_rate == 0) return null;
            const avail = file_size -| (pos + 8);
            return @as(f32, @floatFromInt(@min(size, avail))) / @as(f32, @floatFromInt(byte_rate));
        }
        pos += 8 + size + (size & 1);
    }
    return null;
}

test wavSeconds {
    // 16-bit mono 22050 Hz (44100 bytes/s), 88200 data bytes: 2 s.
    const head = "RIFF" ++ "\x00\x00\x00\x00" ++ "WAVE" ++ "fmt " ++ "\x10\x00\x00\x00" ++ "\x01\x00\x01\x00" ++ "\x22\x56\x00\x00" ++ "\x44\xac\x00\x00" ++ "\x02\x00\x10\x00" ++ "data" ++ "\x88\x58\x01\x00";
    try std.testing.expectEqual(@as(?f32, 2), wavSeconds(head, head.len + 88200));
    try std.testing.expectEqual(@as(?f32, null), wavSeconds("nope", 4));
}
