//! Bink audio (the "FFT" variant: flags bit 12 clear), as binkw32.dll
//! decodes it (docs/re/bink.md). Channels are interleaved into one
//! transform per block; each block yields 16-bit samples, the last
//! sixteenth of it cross-faded into the next block.

const std = @import("std");
const tables_mod = @import("bink_tables.zig");

pub const Error = error{Truncated} || std.mem.Allocator.Error;

/// Least significant bit first from little-endian 32-bit words.
const Bits = struct {
    data: []const u8,
    at: usize = 0,
    cur: u32 = 0,
    left: u6 = 0,

    fn word(self: *Bits) u32 {
        var buf: [4]u8 = @splat(0);
        if (self.at < self.data.len) {
            const n = @min(4, self.data.len - self.at);
            @memcpy(buf[0..n], self.data[self.at..][0..n]);
        }
        self.at += 4;
        return std.mem.readInt(u32, &buf, .little);
    }
    fn read(self: *Bits, n: u6) u32 {
        if (n == 0) return 0;
        const mask: u32 = if (n == 32) 0xffff_ffff else (@as(u32, 1) << @intCast(n)) - 1;
        if (self.left >= n) {
            const v = self.cur & mask;
            self.cur = if (n == 32) 0 else self.cur >> @intCast(n);
            self.left -= n;
            return v;
        }
        const next = self.word();
        const v = (self.cur | (if (self.left == 32) 0 else next << @intCast(self.left))) & mask;
        const used: u6 = n - self.left;
        self.cur = if (used == 32) 0 else next >> @intCast(used);
        self.left = 32 - used;
        return v;
    }
};

pub const Decoder = struct {
    gpa: std.mem.Allocator,
    t: *const tables_mod.Audio,
    channels: u32,
    /// Samples per block, all channels.
    frame_len: u32,
    overlap: u32,
    root: f32,
    bands: [26]u32,
    num_bands: u32,
    first: bool = true,
    prev: []i16,
    coefs: []i16,
    spectrum: []f32,
    out: []i16,
    fft: Fft,

    pub fn init(gpa: std.mem.Allocator, t: *const tables_mod.Audio, sample_rate: u32, channels: u32) Error!Decoder {
        var frame_len: u32 = if (sample_rate >= 44100) 2048 else if (sample_rate >= 22050) 1024 else 512;
        frame_len *= channels;
        const half = frame_len / 2;
        const half_rate = (sample_rate * channels + 1) / 2;
        var d: Decoder = .{
            .gpa = gpa,
            .t = t,
            .channels = channels,
            .frame_len = frame_len,
            .overlap = frame_len / 16,
            .root = @floatCast(@as(f64, t.scale) / @sqrt(@as(f64, @floatFromInt(frame_len)))),
            .bands = undefined,
            .num_bands = 0,
            .prev = try gpa.alloc(i16, frame_len / 16),
            .coefs = try gpa.alloc(i16, frame_len),
            .spectrum = try gpa.alloc(f32, frame_len),
            .out = try gpa.alloc(i16, frame_len),
            .fft = try Fft.init(gpa, frame_len),
        };
        var i: u32 = 0;
        while (i < 25) : (i += 1) {
            const f = t.crit_freqs[i];
            if (f >= half_rate) break;
            d.bands[i] = @max(1, @as(u32, @intCast(@as(u64, f) * half / half_rate)));
        }
        d.num_bands = i;
        d.bands[i] = half;
        @memset(d.prev, 0);
        return d;
    }

    pub fn deinit(self: *Decoder) void {
        self.gpa.free(self.prev);
        self.gpa.free(self.coefs);
        self.gpa.free(self.spectrum);
        self.gpa.free(self.out);
        self.fft.deinit(self.gpa);
    }

    /// Decodes one audio packet (after its size word): a u32 byte count of
    /// output, then blocks until that much is produced. Appends samples
    /// (interleaved).
    pub fn decodePacket(self: *Decoder, packet: []const u8, out: *std.ArrayList(i16)) Error!void {
        if (packet.len < 4) return;
        var left = std.mem.readInt(u32, packet[0..4], .little) / 2;
        var at: usize = 4;
        while (left > 0 and at < packet.len) {
            const used = self.block(packet[at..]);
            at += used;
            var n: u32 = self.frame_len - self.overlap;
            n = @min(n, left);
            try out.appendSlice(self.gpa, self.out[0..n]);
            left -= n;
            if (used == 0) break;
        }
    }

    fn float29(self: *Decoder, b: *Bits) f32 {
        const v = b.read(29);
        const mantissa: f64 = @floatFromInt((v >> 5) & 0x7f_ffff);
        var x = mantissa * self.t.exponents[v & 31];
        if (v & 0x1000_0000 != 0) x = -x;
        return @floatCast(x);
    }

    /// One block into `self.out` (all `frame_len` samples; the first
    /// `frame_len - overlap` are final); returns the bytes used (whole
    /// words).
    pub fn block(self: *Decoder, data: []const u8) usize {
        var b: Bits = .{ .data = data };
        const n = self.frame_len;
        self.spectrum[0] = self.float29(&b);
        self.spectrum[1] = self.float29(&b);
        var quant: [25]f32 = undefined;
        for (quant[0..self.num_bands]) |*q| {
            const v: f64 = @floatFromInt(b.read(8));
            q.* = @floatCast(std.math.pow(f64, self.t.gain_base, v * @as(f64, self.t.gain_step)));
        }
        var i: u32 = 2;
        while (i < n) {
            var j: u32 = if (b.read(1) != 0) i + @as(u32, self.t.runs[b.read(4)]) * 8 else i + 8;
            j = @min(j, n);
            const width: u6 = @intCast(b.read(4));
            if (width == 0) {
                @memset(self.coefs[i..j], 0);
                i = j;
                continue;
            }
            while (i < j) : (i += 1) {
                var v: i32 = @intCast(b.read(width));
                if (v != 0 and b.read(1) != 0) v = -v;
                self.coefs[i] = @truncate(v);
            }
        }
        for (0..self.num_bands) |k| {
            const q = quant[k];
            var bin = self.bands[k];
            while (bin < self.bands[k + 1]) : (bin += 1) {
                self.spectrum[2 * bin] = @as(f32, @floatFromInt(self.coefs[2 * bin])) * q;
                self.spectrum[2 * bin + 1] = @as(f32, @floatFromInt(self.coefs[2 * bin + 1])) * q;
            }
        }
        self.fft.inverseReal(self.spectrum);
        for (self.out, self.spectrum) |*o, x| {
            const v = @round(@as(f64, x) * self.root);
            // x87 rounds halves to even.
            const r = if (@abs(@as(f64, x) * self.root - @trunc(@as(f64, x) * self.root)) == 0.5) 2 * @round(@as(f64, x) * self.root / 2) else v;
            o.* = @intFromFloat(std.math.clamp(r, -32768, 32767));
        }
        // Cross-fade the start with the last block's tail; keep this tail.
        if (!self.first) {
            const ov: i32 = @intCast(self.overlap);
            for (0..self.overlap) |k| {
                const kk: i32 = @intCast(k);
                const sum = (ov - kk) * @as(i32, self.prev[k]) + kk * @as(i32, self.out[k]);
                self.out[k] = @truncate(@divFloor(sum, ov));
            }
        }
        self.first = false;
        @memcpy(self.prev, self.out[n - self.overlap .. n]);
        return @min(b.at, data.len);
    }
};

/// Inverse real DFT of n points, the transform of the DLL's FFT routine:
/// in: x[0] = R[0], x[1] = R[n/2], x[2j] = R[j], x[2j+1] = I[j];
/// out: a[k] = (R[0] + R[n/2] (−1)^k) / 2 + Σ_{j=1}^{n/2−1} (R[j] cos θ +
/// I[j] sin θ), θ = 2πjk/n (no scaling).
const Fft = struct {
    n: u32,
    re: []f64,
    im: []f64,
    cos: []f64,
    sin: []f64,

    fn init(gpa: std.mem.Allocator, n: u32) !Fft {
        var f: Fft = .{ .n = n, .re = try gpa.alloc(f64, n), .im = try gpa.alloc(f64, n), .cos = try gpa.alloc(f64, n / 2), .sin = try gpa.alloc(f64, n / 2) };
        for (0..n / 2) |k| {
            const a = 2 * std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n));
            f.cos[k] = @cos(a);
            f.sin[k] = @sin(a);
        }
        return f;
    }
    fn deinit(self: *Fft, gpa: std.mem.Allocator) void {
        gpa.free(self.re);
        gpa.free(self.im);
        gpa.free(self.cos);
        gpa.free(self.sin);
    }

    fn inverseReal(self: *Fft, x: []f32) void {
        const n = self.n;
        const h = n / 2;
        // Z[j] = w_j (R_j − i I_j) for j ≤ n/2, then a = Re(Σ Z[j] e^{+iθ}).
        @memset(self.re, 0);
        @memset(self.im, 0);
        self.re[0] = 0.5 * @as(f64, x[0]);
        self.re[h] = 0.5 * @as(f64, x[1]);
        for (1..h) |j| {
            self.re[j] = x[2 * j];
            self.im[j] = -@as(f64, x[2 * j + 1]);
        }
        // In-place radix-2, e^{+i...} (bit reversal first).
        var j: u32 = 0;
        for (1..n) |ii| {
            const i: u32 = @intCast(ii);
            var bit = n >> 1;
            while (j & bit != 0) : (bit >>= 1) j ^= bit;
            j |= bit;
            if (i < j) {
                std.mem.swap(f64, &self.re[i], &self.re[j]);
                std.mem.swap(f64, &self.im[i], &self.im[j]);
            }
        }
        var len: u32 = 2;
        while (len <= n) : (len <<= 1) {
            const step = n / len;
            var s: u32 = 0;
            while (s < n) : (s += len) {
                for (0..len / 2) |k| {
                    const wr = self.cos[k * step];
                    const wi = self.sin[k * step];
                    const a = s + @as(u32, @intCast(k));
                    const b = a + len / 2;
                    const tr = self.re[b] * wr - self.im[b] * wi;
                    const ti = self.re[b] * wi + self.im[b] * wr;
                    self.re[b] = self.re[a] - tr;
                    self.im[b] = self.im[a] - ti;
                    self.re[a] += tr;
                    self.im[a] += ti;
                }
            }
        }
        for (0..n) |k| x[k] = @floatCast(self.re[k]);
    }
};

const testing = std.testing;

test "bink audio: inverse real DFT of a single cosine" {
    var f = try Fft.init(testing.allocator, 16);
    defer f.deinit(testing.allocator);
    var x: [16]f32 = @splat(0);
    x[2 * 2] = 1; // R[2]
    f.inverseReal(&x);
    for (x, 0..) |v, k| {
        const want = @cos(2 * std.math.pi * 2 * @as(f64, @floatFromInt(k)) / 16);
        try testing.expectApproxEqAbs(want, v, 1e-6);
    }
}
