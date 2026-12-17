//! Bink video decoder (revision 'i'), written from docs/re/bink.md. The
//! fixed tables come from the user's binkw32.dll (bink_tables.zig).
//!
//! Output: 8-bit planes Y, V (Cr), U (Cb) — the chroma planes at half size,
//! in the order they are coded — plus alpha when the file has one; each
//! plane's size is rounded up to a multiple of 8. Checked bit-exact against
//! the DLL (src/tools/bikref --compare) on the menu videos and mission
//! animations.

const std = @import("std");
const bink = @import("bink.zig");
const tables_mod = @import("bink_tables.zig");
const Tables = tables_mod.Tables;

pub const Error = error{ Truncated, BadData } || std.mem.Allocator.Error;

/// Development: print each block's type for the first rows of a plane.
pub var trace_rows: u32 = 0;

// ------------------------------------------------------------ bits

/// Least significant bit first, from little-endian 32-bit words.
const Bits = struct {
    data: []const u8,
    /// Next word to load (byte offset).
    at: usize,
    cur: u32 = 0,
    left: u6 = 0,

    fn word(self: *Bits) u32 {
        // Past the end reads zeros (the DLL reads whatever follows).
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

    fn bit(self: *Bits) bool {
        return self.read(1) != 0;
    }

    /// Peek n bits without consuming them (n <= 8).
    fn peek(self: *Bits, n: u4) u32 {
        const mask = (@as(u32, 1) << n) - 1;
        if (self.left >= n) return self.cur & mask;
        var buf: [4]u8 = @splat(0);
        if (self.at < self.data.len) {
            const k = @min(4, self.data.len - self.at);
            @memcpy(buf[0..k], self.data[self.at..][0..k]);
        }
        const next = std.mem.readInt(u32, &buf, .little);
        return (self.cur | (if (self.left == 32) 0 else next << @intCast(self.left))) & mask;
    }

    fn skip(self: *Bits, n: u6) void {
        _ = self.read(n);
    }
};

// ------------------------------------------------------------ trees

const Tree = struct {
    shape: *const tables_mod.Tree,
    syms: [16]u8,

    fn decode(self: *const Tree, b: *Bits) u8 {
        const e = self.shape.table[b.peek(self.shape.max_len)];
        b.skip(@intCast(e >> 4));
        return self.syms[e & 15];
    }
};

fn merge(b: *Bits, dst: []u8, first: []const u8, second: []const u8) void {
    var i: usize = 0;
    var j: usize = 0;
    var o: usize = 0;
    while (i < first.len and j < second.len) {
        if (b.bit()) {
            dst[o] = second[j];
            j += 1;
        } else {
            dst[o] = first[i];
            i += 1;
        }
        o += 1;
    }
    while (i < first.len) : (i += 1) {
        dst[o] = first[i];
        o += 1;
    }
    while (j < second.len) : (j += 1) {
        dst[o] = second[j];
        o += 1;
    }
}

fn readTree(b: *Bits, t: *const Tables) Tree {
    const index = b.read(4);
    var tree: Tree = .{ .shape = &t.trees[index], .syms = undefined };
    for (&tree.syms, 0..) |*s, i| s.* = @intCast(i);
    if (index == 0) return tree;
    if (b.bit()) {
        // Explicit: n + 1 symbols, then the unused ones in order.
        const n = b.read(3);
        var used: u16 = 0;
        for (0..n + 1) |i| {
            const s: u8 = @intCast(b.read(4));
            tree.syms[i] = s;
            used |= @as(u16, 1) << @intCast(s);
        }
        var o: usize = n + 1;
        for (0..16) |s| if (used & (@as(u16, 1) << @intCast(s)) == 0) {
            if (o < 16) tree.syms[o] = @intCast(s);
            o += 1;
        };
        return tree;
    }
    const depth = b.read(2);
    var a: [16]u8 = undefined;
    var i: u8 = 0;
    while (i < 16) : (i += 2) {
        if (b.bit()) {
            a[i] = i + 1;
            a[i + 1] = i;
        } else {
            a[i] = i;
            a[i + 1] = i + 1;
        }
    }
    var size: usize = 2;
    var d: u32 = 0;
    while (d < depth) : (d += 1) {
        var out: [16]u8 = undefined;
        var k: usize = 0;
        while (k < 16) : (k += 2 * size) merge(b, out[k..][0 .. 2 * size], a[k..][0..size], a[k + size ..][0..size]);
        a = out;
        size *= 2;
    }
    tree.syms = a;
    return tree;
}

// ------------------------------------------------------------ bundles

const Bundle = struct {
    /// Bits of the per-row count.
    count_bits: u6,
    data: []u8,
    /// Read and end positions in `data`; `dead` after a zero count.
    pos: usize = 0,
    end: usize = 0,
    dead: bool = false,
    tree: Tree = undefined,

    fn init(gpa: std.mem.Allocator, width: u32, per_block: u32, bytes_per: u32) Error!Bundle {
        const n = (width >> 3) * per_block + 511;
        const bits: u6 = @intCast(std.math.log2_int(u32, n) + 1);
        // One refill may hold up to 2^bits - 1 elements (several rows).
        return .{ .count_bits = bits, .data = try gpa.alloc(u8, (@as(usize, 1) << @intCast(bits)) * bytes_per) };
    }
    fn needsData(self: *const Bundle) bool {
        return !self.dead and self.pos == self.end;
    }
    /// Reads the count; null when the bundle has nothing more this plane.
    fn count(self: *Bundle, b: *Bits) ?u32 {
        const n = b.read(self.count_bits);
        if (n == 0) {
            self.dead = true;
            return null;
        }
        self.pos = 0;
        self.end = 0;
        return n;
    }
    fn put(self: *Bundle, v: u8) void {
        if (self.end < self.data.len) self.data[self.end] = v;
        self.end += 1;
    }
    fn next(self: *Bundle) u8 {
        if (self.pos >= self.data.len) return 0;
        defer self.pos += 1;
        return self.data[self.pos];
    }
    fn put16(self: *Bundle, v: i16) void {
        if (self.end * 2 + 2 <= self.data.len) std.mem.writeInt(i16, self.data[self.end * 2 ..][0..2], v, .little);
        self.end += 1;
    }
    fn next16(self: *Bundle) i16 {
        if (self.pos * 2 + 2 > self.data.len) return 0;
        defer self.pos += 1;
        return std.mem.readInt(i16, self.data[self.pos * 2 ..][0..2], .little);
    }
};

const Src = enum { block_types, sub_block_types, colours, patterns, x_off, y_off, intra_dc, inter_dc, runs };

// ------------------------------------------------------------ decoder

pub const Decoder = struct {
    gpa: std.mem.Allocator,
    tables: *const Tables,
    width: u32,
    height: u32,
    alpha: bool,
    gray: bool,
    /// Planes of the current and previous frame: Y, C1, C2, A.
    cur: [4][]u8,
    prev: [4][]u8,
    dims: [4][2]u32,
    bundles: [9]Bundle,
    col_high: [16]Tree = undefined,
    col_last: u8 = 0,

    pub fn init(gpa: std.mem.Allocator, tables: *const Tables, video: bink.Bink) Error!Decoder {
        const w = std.mem.alignForward(u32, video.width, 8);
        const h = std.mem.alignForward(u32, video.height, 8);
        const cw = std.mem.alignForward(u32, (video.width + 1) / 2, 8);
        const ch = std.mem.alignForward(u32, (video.height + 1) / 2, 8);
        var d: Decoder = .{
            .gpa = gpa,
            .tables = tables,
            .width = video.width,
            .height = video.height,
            .alpha = video.flags.alpha,
            .gray = video.flags.grayscale,
            .cur = undefined,
            .prev = undefined,
            .dims = .{ .{ w, h }, .{ cw, ch }, .{ cw, ch }, .{ w, h } },
            .bundles = undefined,
        };
        for (0..4) |p| {
            d.cur[p] = try gpa.alloc(u8, d.dims[p][0] * d.dims[p][1]);
            d.prev[p] = try gpa.alloc(u8, d.dims[p][0] * d.dims[p][1]);
            @memset(d.cur[p], if (p == 1 or p == 2) 128 else 0);
            @memset(d.prev[p], if (p == 1 or p == 2) 128 else 0);
        }
        // Bundles sized for the widest plane.
        d.bundles = .{
            try Bundle.init(gpa, w, 1, 1),
            try Bundle.init(gpa, w >> 1, 1, 1),
            try Bundle.init(gpa, w, 64, 1),
            try Bundle.init(gpa, w, 8, 1),
            try Bundle.init(gpa, w, 1, 1),
            try Bundle.init(gpa, w, 1, 1),
            try Bundle.init(gpa, w, 1, 2),
            try Bundle.init(gpa, w, 1, 2),
            try Bundle.init(gpa, w, 48, 1),
        };
        return d;
    }

    pub fn deinit(self: *Decoder) void {
        for (0..4) |p| {
            self.gpa.free(self.cur[p]);
            self.gpa.free(self.prev[p]);
        }
        for (&self.bundles) |*b| self.gpa.free(b.data);
    }

    /// Plane `p` of the last decoded frame (0 Y, 1 and 2 chroma, 3 alpha)
    /// and its stride.
    pub fn plane(self: *const Decoder, p: usize) struct { pixels: []const u8, stride: u32, height: u32 } {
        return .{ .pixels = self.cur[p], .stride = self.dims[p][0], .height = self.dims[p][1] };
    }

    /// Decodes one video packet into the current planes.
    pub fn decode(self: *Decoder, packet: []const u8) Error!void {
        // The new frame replaces the previous one; skipped blocks copy
        // from it.
        std.mem.swap([4][]u8, &self.cur, &self.prev);
        var at: usize = 0;
        if (self.alpha) {
            if (packet.len < 4) return error.Truncated;
            const size = std.mem.readInt(u32, packet[0..4], .little);
            _ = try self.decodePlane(3, packet, 4);
            at = 4 + size;
        }
        // Luma: preceded by its byte size.
        if (at + 4 > packet.len) return error.Truncated;
        const size = std.mem.readInt(u32, packet[at..][0..4], .little);
        _ = try self.decodePlane(0, packet, at + 4);
        if (self.gray) return;
        const c1 = at + size;
        const c2 = try self.decodePlane(1, packet, c1);
        _ = try self.decodePlane(2, packet, c2);
    }

    fn setLengths(self: *Decoder, width: u32) void {
        const per = [_]u32{ 1, 1, 64, 8, 1, 1, 1, 1, 48 };
        for (&self.bundles, per, 0..) |*b, k, i| {
            const w = if (i == @backingInt(Src.sub_block_types)) width >> 1 else width;
            b.count_bits = @intCast(std.math.log2_int(u32, (w >> 3) * k + 511) + 1);
            b.pos = 0;
            b.end = 0;
            b.dead = false;
        }
    }

    /// Decodes plane `p` from byte `at`; returns the byte offset of the
    /// next unread word.
    fn decodePlane(self: *Decoder, p: usize, data: []const u8, at: usize) Error!usize {
        const t = self.tables;
        var b: Bits = .{ .data = data, .at = at };
        const w = self.dims[p][0];
        const h = self.dims[p][1];
        self.setLengths(w);
        const bs = &self.bundles;
        bs[@backingInt(Src.block_types)].tree = readTree(&b, t);
        bs[@backingInt(Src.sub_block_types)].tree = readTree(&b, t);
        for (&self.col_high) |*tr| tr.* = readTree(&b, t);
        bs[@backingInt(Src.colours)].tree = readTree(&b, t);
        bs[@backingInt(Src.patterns)].tree = readTree(&b, t);
        bs[@backingInt(Src.x_off)].tree = readTree(&b, t);
        bs[@backingInt(Src.y_off)].tree = readTree(&b, t);
        bs[@backingInt(Src.runs)].tree = readTree(&b, t);
        self.col_last = 0;

        const dst = self.cur[p];
        const ref = self.prev[p];
        var y: u32 = 0;
        while (y < h) : (y += 8) {
            self.readBlockTypes(&b, .block_types);
            self.readBlockTypes(&b, .sub_block_types);
            self.readColours(&b);
            self.readPatterns(&b);
            self.readMotion(&b, .x_off);
            self.readMotion(&b, .y_off);
            self.readDc(&b, .intra_dc, false);
            self.readDc(&b, .inter_dc, true);
            self.readRuns(&b);
            var x: u32 = 0;
            while (x < w) : (x += 8) {
                const kind = bs[@backingInt(Src.block_types)].next();
                const at_px = y * w + x;
                if (y / 8 < trace_rows) std.debug.print("p{d} ({d},{d}) type {d} bit {d}\n", .{ p, x / 8, y / 8, kind, (b.at - 4) * 8 + (32 - @as(usize, b.left)) });
                switch (kind) {
                    0 => copyBlock(dst, at_px, ref, at_px, w),
                    1 => {
                        if (y & 8 == 0) {
                            const sub = bs[@backingInt(Src.sub_block_types)].next();
                            var block: [64]u8 = undefined;
                            if (self.decodeContent(&b, sub, &block)) {
                                for (0..16) |r| for (0..16) |c| {
                                    if (y + r < h and x + c < w) dst[(y + r) * w + x + c] = block[(r / 2) * 8 + c / 2];
                                };
                            }
                        }
                        x += 8;
                    },
                    2 => {
                        const mx: i32 = @as(i8, @bitCast(bs[@backingInt(Src.x_off)].next()));
                        const my: i32 = @as(i8, @bitCast(bs[@backingInt(Src.y_off)].next()));
                        copyBlock(dst, at_px, ref, offset(at_px, mx, my, w), w);
                    },
                    4 => {
                        const mx: i32 = @as(i8, @bitCast(bs[@backingInt(Src.x_off)].next()));
                        const my: i32 = @as(i8, @bitCast(bs[@backingInt(Src.y_off)].next()));
                        var pred: [64]u8 = undefined;
                        readBlock(&pred, ref, offset(at_px, mx, my, w), w);
                        const masks = b.read(7);
                        var res: [64]i8 = @splat(0);
                        readResidue(&b, &res, masks);
                        for (0..64) |s| {
                            const k = t.residue_order[s];
                            pred[k] = pred[k] +% @as(u8, @bitCast(res[s]));
                        }
                        writeBlock(dst, at_px, w, &pred);
                    },
                    7 => {
                        const mx: i32 = @as(i8, @bitCast(bs[@backingInt(Src.x_off)].next()));
                        const my: i32 = @as(i8, @bitCast(bs[@backingInt(Src.y_off)].next()));
                        var pred: [64]u8 = undefined;
                        readBlock(&pred, ref, offset(at_px, mx, my, w), w);
                        var coefs: [64]i16 = @splat(0);
                        coefs[0] = bs[@backingInt(Src.inter_dc)].next16();
                        readCoefs(&b, &coefs, t);
                        const q = b.read(4);
                        var out: [64]u8 = undefined;
                        idct(&coefs, &t.inter_quant[q], &out, &pred);
                        writeBlock(dst, at_px, w, &out);
                    },
                    3, 5, 6, 8, 9 => {
                        var block: [64]u8 = undefined;
                        _ = self.decodeContent(&b, kind, &block);
                        writeBlock(dst, at_px, w, &block);
                    },
                    else => return error.BadData,
                }
            }
        }
        // Next plane: the word after the last one read.
        return b.at;
    }

    /// Run, intra, fill, pattern or raw content of one 8x8 block (also the
    /// sub-types of scaled blocks); false for types with no content there.
    fn decodeContent(self: *Decoder, b: *Bits, kind: u8, block: *[64]u8) bool {
        const t = self.tables;
        const bs = &self.bundles;
        const colours = &bs[@backingInt(Src.colours)];
        switch (kind) {
            3 => {
                const scan = &t.run_scans[b.read(4)];
                const runs = &bs[@backingInt(Src.runs)];
                var i: usize = 0;
                while (i < 63) {
                    const one_colour = b.bit();
                    const n = @as(usize, runs.next()) + 1;
                    if (one_colour) {
                        const c = colours.next();
                        for (0..n) |_| {
                            if (i < 64) block[scan[i]] = c;
                            i += 1;
                        }
                    } else {
                        for (0..n) |_| {
                            const c = colours.next();
                            if (i < 64) block[scan[i]] = c;
                            i += 1;
                        }
                    }
                }
                if (i == 63) block[scan[63]] = colours.next();
            },
            5 => {
                var coefs: [64]i16 = @splat(0);
                coefs[0] = bs[@backingInt(Src.intra_dc)].next16();
                readCoefs(b, &coefs, t);
                const q = b.read(4);
                idct(&coefs, &t.intra_quant[q], block, null);
            },
            6 => @memset(block, colours.next()),
            8 => {
                const c0 = colours.next();
                const c1 = colours.next();
                const pats = &bs[@backingInt(Src.patterns)];
                for (0..8) |r| {
                    const row = pats.next();
                    for (0..8) |c| block[r * 8 + c] = if (row >> @intCast(c) & 1 != 0) c1 else c0;
                }
            },
            9 => for (block) |*px| {
                px.* = colours.next();
            },
            else => return false,
        }
        return true;
    }

    // ---- bundle readers (each only when its previous data is used up)

    fn readBlockTypes(self: *Decoder, b: *Bits, which: Src) void {
        const bd = &self.bundles[@backingInt(which)];
        if (!bd.needsData()) return;
        var left = bd.count(b) orelse return;
        if (b.bit()) {
            const v: u8 = @intCast(b.read(4));
            while (left > 0) : (left -= 1) bd.put(v);
            return;
        }
        var last: u8 = 0;
        while (left > 0) {
            const v = bd.tree.decode(b);
            if (v < 12) {
                bd.put(v);
                last = v;
                left -= 1;
            } else {
                const n = self.tables.run_lengths[v - 12];
                for (0..n) |_| bd.put(last);
                left -|= n;
            }
        }
    }

    fn readColours(self: *Decoder, b: *Bits) void {
        const bd = &self.bundles[@backingInt(Src.colours)];
        if (!bd.needsData()) return;
        const n = bd.count(b) orelse return;
        const repeat = b.bit();
        const todo: u32 = if (repeat) 1 else n;
        var v: u8 = 0;
        for (0..todo) |_| {
            const hi = self.col_high[self.col_last].decode(b);
            self.col_last = hi;
            const lo = bd.tree.decode(b);
            v = hi << 4 | lo;
            bd.put(v);
        }
        if (repeat) for (1..n) |_| bd.put(v);
    }

    fn readPatterns(self: *Decoder, b: *Bits) void {
        const bd = &self.bundles[@backingInt(Src.patterns)];
        if (!bd.needsData()) return;
        const n = bd.count(b) orelse return;
        for (0..n) |_| {
            const lo = bd.tree.decode(b);
            const hi = bd.tree.decode(b);
            bd.put(hi << 4 | lo);
        }
    }

    fn readMotion(self: *Decoder, b: *Bits, which: Src) void {
        const bd = &self.bundles[@backingInt(which)];
        if (!bd.needsData()) return;
        const n = bd.count(b) orelse return;
        if (b.bit()) {
            var v: i8 = @intCast(b.read(4));
            if (v != 0 and b.bit()) v = -v;
            for (0..n) |_| bd.put(@bitCast(v));
            return;
        }
        for (0..n) |_| {
            var v: i8 = @intCast(bd.tree.decode(b));
            if (v != 0 and b.bit()) v = -v;
            bd.put(@bitCast(v));
        }
    }

    fn readDc(self: *Decoder, b: *Bits, which: Src, signed: bool) void {
        const bd = &self.bundles[@backingInt(which)];
        if (!bd.needsData()) return;
        var left = bd.count(b) orelse return;
        var v: i32 = undefined;
        if (signed) {
            v = @intCast(b.read(10));
            if (v != 0 and b.bit()) v = -v;
        } else v = @intCast(b.read(11));
        bd.put16(@truncate(v));
        left -= 1;
        while (left > 0) {
            const group = @min(left, 8);
            const bits: u6 = @intCast(b.read(4));
            for (0..group) |_| {
                if (bits != 0) {
                    var d: i32 = @intCast(b.read(bits));
                    if (d != 0 and b.bit()) d = -d;
                    v += d;
                }
                bd.put16(@truncate(v));
            }
            left -= group;
        }
    }

    fn readRuns(self: *Decoder, b: *Bits) void {
        const bd = &self.bundles[@backingInt(Src.runs)];
        if (!bd.needsData()) return;
        const n = bd.count(b) orelse return;
        if (b.bit()) {
            const v: u8 = @intCast(b.read(4));
            for (0..n) |_| bd.put(v);
            return;
        }
        for (0..n) |_| bd.put(bd.tree.decode(b));
    }
};

fn offset(at: u32, mx: i32, my: i32, stride: u32) u32 {
    const o: i64 = @as(i64, at) + @as(i64, my) * stride + mx;
    return @intCast(@max(o, 0));
}

fn copyBlock(dst: []u8, at: u32, src: []const u8, from: u32, stride: u32) void {
    for (0..8) |r| {
        const d = at + r * stride;
        const s = from + r * stride;
        if (d + 8 > dst.len or s + 8 > src.len) continue;
        @memcpy(dst[d..][0..8], src[s..][0..8]);
    }
}

fn readBlock(block: *[64]u8, src: []const u8, from: u32, stride: u32) void {
    for (0..8) |r| {
        const s = from + r * stride;
        if (s + 8 > src.len) {
            @memset(block[r * 8 ..][0..8], 0);
            continue;
        }
        @memcpy(block[r * 8 ..][0..8], src[s..][0..8]);
    }
}

fn writeBlock(dst: []u8, at: u32, stride: u32, block: *const [64]u8) void {
    for (0..8) |r| {
        const d = at + r * stride;
        if (d + 8 > dst.len) continue;
        @memcpy(dst[d..][0..8], block[r * 8 ..][0..8]);
    }
}

// ------------------------------------------------------------ coefficients

const Entry = packed struct(u8) { mode: u2, pos: u6 };

/// The bit-plane coefficient coder; `coefs` is in coefficient order on
/// return (index 0, the DC, is left as it is).
fn readCoefs(b: *Bits, coefs: *[64]i16, t: *const Tables) void {
    var by_scan: [64]i16 = @splat(0);
    var list: [128]u8 = undefined;
    var start: usize = 64;
    var end: usize = 64;
    for ([_][2]u8{ .{ 4, 0 }, .{ 24, 0 }, .{ 44, 0 }, .{ 1, 3 }, .{ 2, 3 }, .{ 3, 3 } }) |e| {
        list[end] = e[0] << 2 | e[1];
        end += 1;
    }
    const n = b.read(4);
    if (n == 0) {
        for (1..64) |s| coefs[t.coef_order[s]] = by_scan[s];
        return;
    }
    var plane: i32 = @intCast(n - 1);
    while (plane >= 0) : (plane -= 1) {
        const mask: i32 = @as(i32, 1) << @intCast(plane);
        const bits: u6 = @intCast(plane);
        // An entry expanded with mode 0 or 1 is looked at again at once
        // (as its new mode); mode 2, mode 3 and a 0 bit move on.
        var i = start;
        while (i < end) {
            const e = list[i];
            if (e == 0 or !b.bit()) {
                i += 1;
                continue;
            }
            const pos: u8 = e >> 2;
            switch (e & 3) {
                0 => {
                    list[i] = (pos + 4) << 2 | 1;
                    decideFour(b, &by_scan, &list, &start, pos, mask, bits);
                },
                1 => {
                    list[i] = pos << 2 | 2;
                    for ([_]u8{ 4, 8, 12 }) |o| {
                        list[end] = (pos + o) << 2 | 2;
                        end += 1;
                    }
                },
                2 => {
                    list[i] = 0;
                    i += 1;
                    decideFour(b, &by_scan, &list, &start, pos, mask, bits);
                },
                else => {
                    by_scan[pos] = value(b, mask, bits);
                    list[i] = 0;
                    i += 1;
                },
            }
        }
    }
    for (1..64) |s| coefs[t.coef_order[s]] = by_scan[s];
}

fn value(b: *Bits, mask: i32, bits: u6) i16 {
    var v: i32 = if (bits == 0) 1 else mask | @as(i32, @intCast(b.read(bits)));
    if (b.bit()) v = -v;
    return @truncate(v);
}

fn decideFour(b: *Bits, by_scan: *[64]i16, list: *[128]u8, start: *usize, pos: u8, mask: i32, bits: u6) void {
    for (0..4) |k| {
        const p: u8 = pos + @as(u8, @intCast(k));
        if (b.bit()) {
            start.* -= 1;
            list[start.*] = p << 2 | 3;
        } else by_scan[p] = value(b, mask, bits);
    }
}

/// The residue coder: `res` by scan position.
fn readResidue(b: *Bits, res: *[64]i8, masks: u32) void {
    var list: [128]u8 = undefined;
    var start: usize = 64;
    var end: usize = 64;
    for ([_][2]u8{ .{ 4, 0 }, .{ 24, 0 }, .{ 44, 0 }, .{ 0, 2 } }) |e| {
        list[end] = e[0] << 2 | e[1];
        end += 1;
    }
    var nz: [64]u8 = undefined;
    var nz_len: usize = 0;
    var used: u32 = 0;
    const passes = b.read(3) + 1;
    var mask: i8 = @intCast(@as(u32, 1) << @intCast(passes - 1));
    var pass: u32 = 0;
    outer: while (pass < passes) : (pass += 1) {
        for (nz[0..nz_len]) |p| {
            if (!b.bit()) continue;
            res[p] = if (res[p] < 0) res[p] -% mask else res[p] +% mask;
            const done = used == masks;
            used += 1;
            if (done) break :outer;
        }
        var i = start;
        while (i < end) {
            const e = list[i];
            if (e == 0 or !b.bit()) {
                i += 1;
                continue;
            }
            const pos: u8 = e >> 2;
            switch (e & 3) {
                0, 2 => {
                    if (e & 3 == 0) list[i] = (pos + 4) << 2 | 1 else {
                        list[i] = 0;
                        i += 1;
                    }
                    for (0..4) |k| {
                        const p: u8 = pos + @as(u8, @intCast(k));
                        if (b.bit()) {
                            start -= 1;
                            list[start] = p << 2 | 3;
                        } else {
                            nz[nz_len] = p;
                            nz_len += 1;
                            res[p] = if (b.bit()) -mask else mask;
                            const done = used == masks;
                            used += 1;
                            if (done) break :outer;
                        }
                    }
                },
                1 => {
                    list[i] = pos << 2 | 2;
                    for ([_]u8{ 4, 8, 12 }) |o| {
                        list[end] = (pos + o) << 2 | 2;
                        end += 1;
                    }
                },
                else => {
                    nz[nz_len] = pos;
                    nz_len += 1;
                    res[pos] = if (b.bit()) -mask else mask;
                    list[i] = 0;
                    i += 1;
                    const done = used == masks;
                    used += 1;
                    if (done) break :outer;
                },
            }
        }
        mask >>= 1;
    }
}

// ------------------------------------------------------------ IDCT

fn butterfly(a: [8]i32) [8]i32 {
    const s0 = a[0] + a[4];
    const d0 = a[0] - a[4];
    const s2 = a[2] + a[6];
    const d2 = a[2] - a[6];
    const e0 = s0 + s2;
    const e3 = s0 - s2;
    const tt = ((d2 *% 2896) >> 11) - s2;
    const e1 = d0 + tt;
    const e2 = d0 - tt;
    const p = a[3] + a[5];
    const m = a[5] - a[3];
    const q = a[1] + a[7];
    const n = a[1] - a[7];
    const o0 = q + p;
    const w = ((n + m) *% 3784) >> 11;
    const b1 = ((m *% -5352) >> 11) - o0 + w;
    const b2 = (((q - p) *% 2896) >> 11) - b1;
    const b3 = ((n *% 2217) >> 11) - w + b2;
    return .{ e0 + o0, e1 + b1, e2 + b2, e3 - b3, e3 + b3, e2 - b2, e1 - b1, e0 - o0 };
}

/// Dequantise and transform; adds to `pred` when given.
fn idct(coefs: *const [64]i16, quant: *const [64]i32, out: *[64]u8, pred: ?*const [64]u8) void {
    var tmp: [64]i32 = undefined;
    for (0..8) |c| {
        var a: [8]i32 = undefined;
        var ac = false;
        for (0..8) |r| {
            a[r] = (@as(i32, coefs[r * 8 + c]) *% quant[r * 8 + c]) >> 11;
            if (r > 0 and coefs[r * 8 + c] != 0) ac = true;
        }
        const col = if (ac) butterfly(a) else @as([8]i32, @splat(a[0]));
        for (0..8) |r| tmp[r * 8 + c] = col[r];
    }
    for (0..8) |r| {
        const row = butterfly(tmp[r * 8 ..][0..8].*);
        for (0..8) |c| {
            const v: u8 = @truncate(@as(u32, @bitCast((row[c] + 127) >> 8)));
            out[r * 8 + c] = if (pred) |p| p[r * 8 + c] +% v else v;
        }
    }
}

const testing = std.testing;

test "bink bits: least significant bit first across words" {
    const data = [_]u8{ 0b1010_0110, 0, 0, 0x80, 0x03, 0, 0, 0 };
    var b: Bits = .{ .data = &data, .at = 0 };
    try testing.expectEqual(@as(u32, 0b0110), b.read(4));
    try testing.expectEqual(@as(u32, 0b1010), b.read(4));
    try testing.expectEqual(@as(u32, 0), b.read(23));
    // Bit 31 of the first word, then bits 0..1 of the second.
    try testing.expectEqual(@as(u32, 0b111), b.read(3) & 0b111);
    try testing.expectEqual(@as(usize, 8), b.at);
}

test "bink trees: merging two groups by bits" {
    // Bits 1, 0, 1, then the rest: second, first, second, then first's rest.
    const data = [_]u8{ 0b101, 0, 0, 0 };
    var b: Bits = .{ .data = &data, .at = 0 };
    var out: [4]u8 = undefined;
    merge(&b, &out, &.{ 0, 1 }, &.{ 2, 3 });
    try testing.expectEqualSlices(u8, &.{ 2, 0, 3, 1 }, &out);
}

test "bink idct: a DC-only block is flat" {
    var coefs: [64]i16 = @splat(0);
    coefs[0] = 64;
    var quant: [64]i32 = @splat(0);
    quant[0] = 2048 * 8; // (64 × 2048 × 8) >> 11 = 512; (512 + 127) >> 8 = 2
    var out: [64]u8 = undefined;
    idct(&coefs, &quant, &out, null);
    for (out) |v| try testing.expectEqual(@as(u8, 2), v);
}
