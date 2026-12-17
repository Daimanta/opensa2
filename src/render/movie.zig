//! A Bink video on a streaming texture: decodes with our decoder
//! (armada.bink_video), converts to RGBA and uploads each frame it is
//! drawn. Plays at the file's frame rate; can loop or stop at the end.

const std = @import("std");
const armada = @import("armada");
const sg = @import("sokol").gfx;
const ui = @import("ui.zig");
const Audio = @import("audio.zig").Audio;

pub const Movie = struct {
    gpa: std.mem.Allocator,
    file: armada.bink.Bink,
    decoder: armada.bink_video.Decoder,
    rgba: []u8,
    texture: ui.Texture,
    /// The frame now shown.
    frame: u32 = 0,
    /// Seconds into the current frame.
    clock: f64 = 0,
    /// At the last frame and not looping.
    finished: bool = false,
    /// Sound: the first audio track, decoded as frames are shown and
    /// pushed to `sound` (see `playSound`).
    audio: ?armada.bink_audio.Decoder = null,
    channels: u32 = 1,
    sound: ?*Audio = null,
    samples: std.ArrayList(i16) = .empty,
    /// The last frame whose audio was pushed.
    heard: ?u32 = null,

    /// Takes `data` (allocated with `gpa`): frames are decoded from it as
    /// they play, and `deinit` frees it.
    pub fn open(gpa: std.mem.Allocator, tables: *const armada.bink_tables.Tables, data: []const u8, label: [*:0]const u8) !Movie {
        const file = try armada.bink.parse(gpa, data);
        var decoder = try armada.bink_video.Decoder.init(gpa, tables, file);
        errdefer decoder.deinit();
        const rgba = try gpa.alloc(u8, file.width * file.height * 4);
        const image = sg.makeImage(.{
            .usage = .{ .write_transient = true },
            .width = @intCast(file.width),
            .height = @intCast(file.height),
            .pixel_format = .RGBA8,
            .label = label,
        });
        var movie: Movie = .{
            .gpa = gpa,
            .file = file,
            .decoder = decoder,
            .rgba = rgba,
            .texture = .{
                .image = image,
                .view = sg.makeView(.{ .texture = .{ .image = image } }),
                .width = @floatFromInt(file.width),
                .height = @floatFromInt(file.height),
            },
        };
        try movie.show(0);
        return movie;
    }

    /// Plays the first audio track through `audio` from now on (from the
    /// frame shown now).
    pub fn playSound(self: *Movie, tables: *const armada.bink_tables.Tables, audio: *Audio) !void {
        if (self.file.audio.len == 0) return;
        const track = self.file.audio[0];
        // Flags bit 12: the DCT variant, which our decoder does not do.
        if (track.flags & 0x1000 != 0) return;
        self.channels = if (track.flags & 0x2000 != 0) 2 else 1;
        self.audio = try armada.bink_audio.Decoder.init(self.gpa, &tables.audio, track.sample_rate, self.channels);
        self.sound = audio;
        audio.streamStart(track.sample_rate, self.channels);
        self.heard = null;
        self.hear(self.frame);
    }

    /// Decodes and pushes the audio of frame `n` (once).
    fn hear(self: *Movie, n: u32) void {
        const a = &(self.audio orelse return);
        const out = self.sound orelse return;
        if (self.heard) |h| if (n <= h) return;
        self.heard = n;
        const p = self.file.packet(n) catch return;
        if (p.len < 4) return;
        const size = std.mem.readInt(u32, p[0..4], .little);
        if (size < 4 or size > p.len - 4) return;
        self.samples.clearRetainingCapacity();
        a.decodePacket(p[4..][0..size], &self.samples) catch return;
        out.streamPush(self.samples.items, self.channels);
    }

    pub fn deinit(self: *Movie) void {
        if (self.sound) |s| s.streamStop();
        if (self.audio) |*a| a.deinit();
        self.samples.deinit(self.gpa);
        self.texture.deinit();
        self.decoder.deinit();
        self.gpa.free(self.rgba);
        self.gpa.free(self.file.audio);
        self.gpa.free(self.file.index);
        self.gpa.free(self.file.data);
    }

    /// Back to the first frame.
    pub fn rewind(self: *Movie) void {
        self.clock = 0;
        self.finished = false;
        self.show(0) catch {};
    }

    /// Moves `dt` seconds on; at the end wraps to the start when `loop`,
    /// else stays on the last frame (`finished`).
    pub fn advance(self: *Movie, dt: f64, loop: bool) void {
        const fps = self.file.fps();
        if (fps <= 0 or self.finished) return;
        self.clock += dt;
        const step = 1.0 / fps;
        // Never more than a few frames per call (a stalled window).
        var budget: u32 = 4;
        while (self.clock >= step and budget > 0) : (budget -= 1) {
            self.clock -= step;
            if (self.frame + 1 < self.file.frames) {
                self.show(self.frame + 1) catch return;
            } else if (loop) {
                self.show(0) catch return;
            } else {
                self.finished = true;
                self.clock = 0;
                return;
            }
        }
        if (budget == 0) self.clock = 0;
    }

    /// Uploads the current frame; call once in every frame the texture is
    /// drawn (a transient image holds its pixels for one frame).
    pub fn upload(self: *Movie) void {
        sg.writeImageTransient(.{
            .src = .{ .data = .{ .ptr = self.rgba.ptr, .size = self.rgba.len } },
            .dst = .{ .image = self.texture.image },
            .size = .{ .width = @intCast(self.file.width), .height = @intCast(self.file.height), .num_slices = 1 },
        });
    }

    fn show(self: *Movie, n: u32) !void {
        // Frames build on the previous one: going back means starting
        // from the first (a keyframe).
        if (n < self.frame or (n == 0 and self.frame == 0)) {
            try self.decoder.decode(try self.file.video(0));
            self.frame = 0;
        }
        while (self.frame < n) {
            self.frame += 1;
            try self.decoder.decode(try self.file.video(self.frame));
            self.hear(self.frame);
        }
        toRgba(&self.decoder, self.rgba, self.file.width, self.file.height);
    }
};

/// BT.601 studio range, as the game's colour conversion (within ±3).
pub fn toRgba(d: *const armada.bink_video.Decoder, out: []u8, w: u32, h: u32) void {
    const y_plane = d.plane(0);
    const v_plane = d.plane(1);
    const u_plane = d.plane(2);
    for (0..h) |yy| for (0..w) |xx| {
        const Y = (@as(i32, y_plane.pixels[yy * y_plane.stride + xx]) - 16) * 298;
        const V = @as(i32, v_plane.pixels[(yy / 2) * v_plane.stride + xx / 2]) - 128;
        const U = @as(i32, u_plane.pixels[(yy / 2) * u_plane.stride + xx / 2]) - 128;
        const o = (yy * w + xx) * 4;
        out[o] = clamp((Y + 409 * V + 128) >> 8);
        out[o + 1] = clamp((Y - 100 * U - 208 * V + 128) >> 8);
        out[o + 2] = clamp((Y + 516 * U + 128) >> 8);
        out[o + 3] = 255;
    };
}

fn clamp(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}
