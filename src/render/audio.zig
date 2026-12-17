//! Sound: WAV clips from the install's sounds/ folder (effects, voiceover,
//! music; 8- and 16-bit PCM), mixed in software and pushed to sokol-audio
//! once per frame. Event sounds (unit voices) come from events.dat, where
//! an event lists `Sound <race> "file.wav"` choices.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const saudio = @import("sokol").audio;
const armada = @import("armada");

pub const Clip = struct {
    /// Mono samples in -1..1.
    samples: []f32,
    rate: f32,
};

/// Decodes a PCM WAV (8-bit unsigned or 16-bit signed, any channel count,
/// mixed down to mono).
pub fn decodeWav(gpa: Allocator, bytes: []const u8) !Clip {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.NotWav;
    var pos: usize = 12;
    var channels: u16 = 0;
    var bits: u16 = 0;
    var rate: u32 = 0;
    var format: u16 = 0;
    while (pos + 8 <= bytes.len) {
        const id = bytes[pos..][0..4];
        const size = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
        const body = bytes[pos + 8 .. @min(pos + 8 + size, bytes.len)];
        if (std.mem.eql(u8, id, "fmt ") and body.len >= 16) {
            format = std.mem.readInt(u16, body[0..2], .little);
            channels = std.mem.readInt(u16, body[2..4], .little);
            rate = std.mem.readInt(u32, body[4..8], .little);
            bits = std.mem.readInt(u16, body[14..16], .little);
        } else if (std.mem.eql(u8, id, "data")) {
            if (format != 1 or channels == 0 or (bits != 8 and bits != 16)) return error.Unsupported;
            const frame = @as(usize, channels) * (bits / 8);
            const n = body.len / frame;
            const out = try gpa.alloc(f32, n);
            for (out, 0..) |*o, i| {
                var acc: f32 = 0;
                for (0..channels) |c| {
                    const at = i * frame + c * (bits / 8);
                    acc += if (bits == 8)
                        (@as(f32, @floatFromInt(body[at])) - 128) / 128
                    else
                        @as(f32, @floatFromInt(std.mem.readInt(i16, body[at..][0..2], .little))) / 32768;
                }
                o.* = acc / @as(f32, @floatFromInt(channels));
            }
            return .{ .samples = out, .rate = @floatFromInt(rate) };
        }
        pos += 8 + size + (size & 1);
    }
    return error.NoData;
}

const Voice = struct {
    clip: *const Clip,
    pos: f64 = 0,
    gain: [2]f32,
    looping: bool = false,
    /// Who started it (e.g. a mission's audio message id; 0: no one), so
    /// it can be stopped.
    tag: i32 = 0,
};

/// Copies of one effect sound playing at once, and the seconds between
/// two starts of it (see `start`).
const same_clip_max = 3;
const same_clip_gap = 0.15;

/// Stereo frames a stream can hold ahead of playback (about 6 s at 44.1 kHz).
const stream_frames = 1 << 18;

pub const Audio = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    dir: Io.Dir,
    /// Lowercased file name -> path under sounds/.
    files: std.StringHashMapUnmanaged([]const u8) = .empty,
    clips: std.StringHashMapUnmanaged(?*Clip) = .empty,
    events: ?armada.blocks.BlockFile = null,
    voices: [32]?Voice = @splat(null),
    music: ?Voice = null,
    rate: f32 = 44100,
    buffer: []f32 = &.{},
    prng: std.Random.DefaultPrng = .init(0x5eed),
    enabled: bool = false,
    volume: f32 = 0.8,
    music_volume: f32 = 0.35,
    /// The player's music volume setting, 0..1 (scales `music_volume`).
    music_scale: f32 = 1,
    /// Scale for untagged sounds (effects); mission scripts lower it in
    /// cutscenes (MuteSounds).
    effects_scale: f32 = 1,
    /// The player's effects and voice volume settings, 0..1 (the game's
    /// AudioSound::mGetCurrentVolume: the profile's volume for the
    /// sound's category / 20).
    effects_volume: f32 = 1,
    voice_volume: f32 = 1,
    /// Sound pushed as it is decoded (a video's audio track).
    stream: Stream = .{},
    /// Sounds and music hold where they are (AudioManager::PauseAudio,
    /// while a cinematic movie plays); the stream still plays.
    paused: bool = false,

    pub const Stream = struct {
        /// Ring of stereo frames in -1..1.
        ring: []f32 = &.{},
        /// Frames written and read so far (read is fractional: resampling).
        written: u64 = 0,
        read: f64 = 0,
        rate: f32 = 44100,
        on: bool = false,
    };

    /// Starts a stream of `channels` (1 or 2) at `rate`, dropping any
    /// earlier one.
    pub fn streamStart(self: *Audio, rate: u32, channels: u32) void {
        _ = channels;
        if (self.stream.ring.len == 0) self.stream.ring = self.gpa.alloc(f32, 2 * stream_frames) catch return;
        self.stream.written = 0;
        self.stream.read = 0;
        self.stream.rate = @floatFromInt(rate);
        self.stream.on = true;
    }

    /// Appends interleaved 16-bit samples of `channels` channels.
    pub fn streamPush(self: *Audio, samples: []const i16, channels: u32) void {
        if (!self.stream.on or self.stream.ring.len == 0) return;
        const frames = samples.len / channels;
        for (0..frames) |k| {
            // Full: drop the oldest (should not happen: videos push about
            // as fast as they play).
            const at: usize = @intCast((self.stream.written % stream_frames) * 2);
            const l: f32 = @as(f32, @floatFromInt(samples[k * channels])) / 32768;
            const r: f32 = if (channels > 1) @as(f32, @floatFromInt(samples[k * channels + 1])) / 32768 else l;
            self.stream.ring[at] = l;
            self.stream.ring[at + 1] = r;
            self.stream.written += 1;
        }
    }

    pub fn streamStop(self: *Audio) void {
        self.stream.on = false;
    }

    fn mixStream(self: *Audio, out: []f32) void {
        const st = &self.stream;
        if (!st.on) return;
        const step: f64 = st.rate / self.rate;
        var i: usize = 0;
        while (i < out.len) : (i += 2) {
            const frame: u64 = @intFromFloat(st.read);
            if (frame >= st.written) break; // nothing decoded yet
            const at: usize = @intCast((frame % stream_frames) * 2);
            out[i] += st.ring[at] * self.volume;
            out[i + 1] += st.ring[at + 1] * self.volume;
            st.read += step;
        }
    }

    pub fn init(gpa: Allocator, io: Io, install_dir: Io.Dir) !Audio {
        var self: Audio = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .dir = undefined };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        self.dir = try armada.files.openDir(io, install_dir, "sounds");
        var walker = try self.dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.ascii.endsWithIgnoreCase(entry.basename, ".wav")) continue;
            try self.files.put(a, try std.ascii.allocLowerString(a, entry.basename), try a.dupe(u8, entry.path));
        }
        if (install_dir.readFileAlloc(io, "events.dat", a, .limited(8 * 1024 * 1024))) |src| {
            self.events = try armada.blocks.parse(a, src);
        } else |_| {}
        saudio.setup(.{ .sample_rate = 44100, .num_channels = 2, .logger = .{ .func = @import("log.zig").func } });
        self.enabled = saudio.isvalid();
        if (self.enabled) self.rate = @floatFromInt(saudio.sampleRate());
        self.buffer = try gpa.alloc(f32, 2 * 8192);
        return self;
    }

    pub fn deinit(self: *Audio) void {
        if (self.enabled) saudio.shutdown();
        if (self.stream.ring.len > 0) self.gpa.free(self.stream.ring);
        var it = self.clips.valueIterator();
        while (it.next()) |c| if (c.*) |loaded| {
            self.gpa.free(loaded.samples);
            self.gpa.destroy(loaded);
        };
        self.clips.deinit(self.gpa);
        self.gpa.free(self.buffer);
        self.dir.close(self.io);
        self.arena.deinit();
    }

    pub fn clip(self: *Audio, name: []const u8) ?*const Clip {
        if (name.len == 0) return null;
        const a = self.arena.allocator();
        const key = std.ascii.allocLowerString(a, name) catch return null;
        const gop = self.clips.getOrPut(self.gpa, key) catch return null;
        if (!gop.found_existing) {
            gop.value_ptr.* = null;
            const path = self.files.get(key) orelse return null;
            const bytes = self.dir.readFileAlloc(self.io, path, self.gpa, .limited(64 * 1024 * 1024)) catch return null;
            defer self.gpa.free(bytes);
            const c = decodeWav(self.gpa, bytes) catch return null;
            const ptr = self.gpa.create(Clip) catch return null;
            ptr.* = c;
            gop.value_ptr.* = ptr;
        }
        return gop.value_ptr.*;
    }

    /// Plays a clip at `gain` (0..1), `pan` (-1 left .. 1 right).
    pub fn play(self: *Audio, name: []const u8, gain: f32, pan: f32) void {
        self.playTagged(name, gain, pan, 0);
    }

    /// As `play`, marked with `tag` for `stop`.
    pub fn playTagged(self: *Audio, name: []const u8, gain: f32, pan: f32, tag: i32) void {
        const g = if (tag == 0) gain * self.effects_scale * self.effects_volume else gain;
        self.start(name, g, pan, tag);
    }

    /// Speech (unit responses, voice-overs) at `gain` x the voice volume,
    /// marked with `tag` (0: none).
    pub fn playVoice(self: *Audio, name: []const u8, gain: f32, pan: f32, tag: i32) void {
        self.start(name, gain * self.voice_volume, pan, tag);
    }

    fn start(self: *Audio, name: []const u8, g: f32, pan: f32, tag: i32) void {
        if (!self.enabled or g <= 0.01) return;
        const c = self.clip(name) orelse return;
        // Effects (untagged): at most `same_clip_max` copies of one sound
        // at a time, and none started within `same_clip_gap` s of the last
        // (a fleet going to warp together is heard as one, not twenty).
        // An opensa2 rule: the original's limit is not traced.
        if (tag == 0) {
            var copies: usize = 0;
            for (self.voices) |slot| if (slot) |v| if (v.clip == c) {
                copies += 1;
                if (v.pos < same_clip_gap * self.rate) return;
            };
            if (copies >= same_clip_max) return;
        }
        const p = std.math.clamp(pan, -1, 1);
        const v: Voice = .{ .clip = c, .gain = .{ g * (1 - @max(p, 0)), g * (1 + @min(p, 0)) }, .tag = tag };
        for (&self.voices) |*slot| if (slot.* == null) {
            slot.* = v;
            return;
        };
        // All busy: replace the voice closest to its end.
        var best: usize = 0;
        var best_left: f64 = std.math.inf(f64);
        for (self.voices, 0..) |slot, i| {
            const left = @as(f64, @floatFromInt(slot.?.clip.samples.len)) - slot.?.pos;
            if (left < best_left) {
                best = i;
                best_left = left;
            }
        }
        self.voices[best] = v;
    }

    /// Stops the voices started with `tag` (not 0).
    pub fn stop(self: *Audio, tag: i32) void {
        if (tag == 0) return;
        for (&self.voices) |*slot| if (slot.*) |v| {
            if (v.tag == tag) slot.* = null;
        };
    }

    /// An event's `Text` (its localised string key) and `TriggerInterval`
    /// (seconds between two triggers; GameEvent::TriggerEvent 0x479880).
    /// The interval defaults to 1 s (GameEvent::ReadList 0x47b9f0 sets
    /// +0x10 to 1.0 before reading the block).
    /// An events.dat event's settings: chat text, TriggerInterval,
    /// `Global` (heard by every player, not only the object's team),
    /// `SaveLocation` (Space jumps there), and its minimap `Marker`
    /// (MessageMark: radius, shrink a second, seconds, colour).
    pub const EventInfo = struct {
        text: []const u8 = "",
        interval: f32 = 1,
        global: bool = false,
        save_location: bool = false,
        marker: ?Marker = null,
    };
    pub const Marker = struct { radius: f32 = 128, shrink: f32 = 0.025, time: f32 = 4, colour: [3]f32 = .{ 1, 0, 0 } };
    pub fn eventInfo(self: *const Audio, event: []const u8) EventInfo {
        const file = self.events orelse return .{};
        const block = file.find(event) orelse return .{};
        var out: EventInfo = .{};
        for (block.lines) |line| {
            if (line.tokens.len < 2) continue;
            const k = line.tokens[0].text;
            if (std.ascii.eqlIgnoreCase(k, "Text")) out.text = std.mem.trim(u8, line.tokens[1].text, "\"");
            if (std.ascii.eqlIgnoreCase(k, "TriggerInterval")) out.interval = std.fmt.parseFloat(f32, line.tokens[1].text) catch out.interval;
        }
        // One-word lines (`Global`, `SaveLocation`) and the marker line.
        for (block.lines) |line| {
            if (line.tokens.len == 0) continue;
            const k = line.tokens[0].text;
            if (std.ascii.eqlIgnoreCase(k, "Global")) out.global = true;
            if (std.ascii.eqlIgnoreCase(k, "SaveLocation")) out.save_location = true;
            if (std.ascii.eqlIgnoreCase(k, "Marker")) {
                var mk: Marker = .{};
                var i: usize = 1;
                while (i < line.tokens.len) : (i += 1) {
                    const name = line.tokens[i].text;
                    const num = struct {
                        fn f(toks: anytype, at: usize, d: f32) f32 {
                            if (at >= toks.len) return d;
                            return std.fmt.parseFloat(f32, toks[at].text) catch d;
                        }
                    }.f;
                    if (std.ascii.eqlIgnoreCase(name, "radius")) {
                        mk.radius = num(line.tokens, i + 1, mk.radius);
                        i += 1;
                    } else if (std.ascii.eqlIgnoreCase(name, "shrink")) {
                        mk.shrink = num(line.tokens, i + 1, mk.shrink);
                        i += 1;
                    } else if (std.ascii.eqlIgnoreCase(name, "time")) {
                        mk.time = num(line.tokens, i + 1, mk.time);
                        i += 1;
                    } else if (std.ascii.eqlIgnoreCase(name, "color") or std.ascii.eqlIgnoreCase(name, "colour")) {
                        for (0..3) |c| mk.colour[c] = num(line.tokens, i + 1 + c, mk.colour[c]);
                        i += 3;
                    }
                }
                out.marker = mk;
            }
        }
        return out;
    }

    /// Plays one of the sounds of `event` (events.dat) suited to `race`.
    pub fn playEvent(self: *Audio, event: []const u8, race: []const u8, gain: f32) void {
        const file = self.events orelse return;
        const block = file.find(event) orelse return;
        var choices: [32][]const u8 = undefined;
        var n: usize = 0;
        for (block.lines) |line| {
            if (line.tokens.len < 2 or !std.ascii.eqlIgnoreCase(line.tokens[0].text, "Sound")) continue;
            var name = line.tokens[line.tokens.len - 1].text;
            if (line.tokens.len >= 3) {
                const tag = std.mem.trim(u8, line.tokens[1].text, "<>");
                if (!std.ascii.eqlIgnoreCase(tag, race)) continue;
            }
            name = std.mem.trim(u8, name, "\"");
            if (n < choices.len) {
                choices[n] = name;
                n += 1;
            }
        }
        if (n == 0) return;
        // events.dat holds the units' spoken responses.
        self.playVoice(choices[self.prng.random().uintLessThan(usize, n)], gain, 0, 0);
    }

    pub fn playMusic(self: *Audio, name: []const u8) void {
        const c = self.clip(name) orelse return;
        self.music = .{ .clip = c, .gain = .{ 1, 1 }, .looping = true };
    }

    /// Mixes and pushes what the audio device expects; call every frame.
    pub fn update(self: *Audio) void {
        if (!self.enabled) return;
        const frames: usize = @intCast(@min(@max(saudio.expect(), 0), self.buffer.len / 2));
        if (frames == 0) return;
        const out = self.buffer[0 .. frames * 2];
        @memset(out, 0);
        if (!self.paused) {
            for (&self.voices) |*slot| {
                if (slot.*) |*v| {
                    if (!mixVoice(v, out, self.rate, self.volume)) slot.* = null;
                }
            }
            if (self.music) |*v| {
                if (!mixVoice(v, out, self.rate, self.music_volume * self.music_scale)) self.music = null;
            }
        }
        self.mixStream(out);
        for (out) |*s| s.* = std.math.clamp(s.*, -1, 1);
        _ = saudio.push(&out[0], @intCast(frames));
    }

    /// Adds `v` into `out` (stereo); false once it has finished.
    fn mixVoice(v: *Voice, out: []f32, rate: f32, volume: f32) bool {
        const samples = v.clip.samples;
        if (samples.len == 0) return false;
        const step: f64 = v.clip.rate / rate;
        var i: usize = 0;
        while (i < out.len) : (i += 2) {
            if (v.pos >= @as(f64, @floatFromInt(samples.len))) {
                if (!v.looping) return false;
                v.pos -= @floatFromInt(samples.len);
            }
            const s = samples[@intFromFloat(v.pos)];
            out[i] += s * v.gain[0] * volume;
            out[i + 1] += s * v.gain[1] * volume;
            v.pos += step;
        }
        return true;
    }
};

test "decode 8- and 16-bit wav" {
    const gpa = std.testing.allocator;
    // 16-bit mono, two samples: 16384, -16384.
    const wav16 = "RIFF" ++ "\x28\x00\x00\x00" ++ "WAVE" ++ "fmt " ++ "\x10\x00\x00\x00" ++ "\x01\x00\x01\x00" ++ "\x22\x56\x00\x00" ++ "\x44\xac\x00\x00" ++ "\x02\x00\x10\x00" ++ "data" ++ "\x04\x00\x00\x00" ++ "\x00\x40\x00\xc0";
    const c = try decodeWav(gpa, wav16);
    defer gpa.free(c.samples);
    try std.testing.expectEqual(@as(f32, 22050), c.rate);
    try std.testing.expectEqualSlices(f32, &.{ 0.5, -0.5 }, c.samples);
    const wav8 = "RIFF" ++ "\x26\x00\x00\x00" ++ "WAVE" ++ "fmt " ++ "\x10\x00\x00\x00" ++ "\x01\x00\x01\x00" ++ "\x22\x56\x00\x00" ++ "\x22\x56\x00\x00" ++ "\x01\x00\x08\x00" ++ "data" ++ "\x02\x00\x00\x00" ++ "\x80\xc0";
    const d = try decodeWav(gpa, wav8);
    defer gpa.free(d.samples);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0.5 }, d.samples);
}
