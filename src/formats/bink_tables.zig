//! The fixed tables of Bink video (revision 'i'), read from the user's
//! binkw32.dll at run time (Armada II ships version 1.x of November 2001).
//! Nothing from the DLL is kept in this repository; the addresses below
//! say where each table lives in that DLL (see docs/re/bink.md), and every
//! table is checked before use.

const std = @import("std");
const pe = @import("pe.zig");

pub const Error = error{ NotPe, UnsupportedBinkDll };

const image_base: u32 = 0x3000_0000;
const tree_pointers: u32 = 0x3006_1bc0; // 16 pointers to decode tables
const tree_lengths: u32 = 0x3004_6f50; // 16 maximum code lengths
const run_lengths_at: u32 = 0x3004_6f60; // codes 12..15 of block types
const run_scans_at: u32 = 0x3004_6770; // 16 × 64 scan orders (run blocks)
const intra_quant_at: u32 = 0x3004_7170; // 16 × 64 i32
const inter_quant_at: u32 = 0x3004_9170; // 16 × 64 i32
const coef_copy_at: u32 = 0x3001_6290; // unrolled copy: scan → coefficient
const coef_copy_end: u32 = 0x3001_63a1;
const residue_add_at: u32 = 0x3001_68d0; // unrolled adds: scan → pixel
const residue_add_end: u32 = 0x3001_6bdc;
// Audio.
const crit_freqs_at: u32 = 0x3006_2688; // 25 u32 band edges (Hz)
const audio_runs_at: u32 = 0x3006_27b8; // 16 run lengths (× 8 coefficients)
const exponents_at: u32 = 0x3006_27c8; // 32 f64: 2^(e − 23)
const gain_step_at: u32 = 0x3004_7024; // f32: quantiser q → 10^(q × step)
const gain_base_at: u32 = 0x3004_7028; // f64: 10
const scale_at: u32 = 0x3004_7048; // f32: output scale numerator (÷ √n)

pub const Tree = struct {
    /// Bits to peek.
    max_len: u4,
    /// 2^max_len entries used: high nibble bits used, low nibble symbol
    /// index. A copy: the tables do not point into the DLL's bytes.
    table: [256]u8,
};

pub const Tables = struct {
    trees: [16]Tree,
    run_lengths: [4]u8,
    run_scans: [16][64]u8,
    intra_quant: [16][64]i32,
    inter_quant: [16][64]i32,
    /// Scan position → coefficient index (position 0 is the DC).
    coef_order: [64]u8,
    /// Scan position → pixel index (row × 8 + column).
    residue_order: [64]u8,
    audio: Audio,
};

pub const Audio = struct {
    /// Band edges in Hz (0 first).
    crit_freqs: [25]u32,
    /// Run lengths in units of 8 coefficients.
    runs: [16]u8,
    /// Float exponents: value = mantissa × exponents[e].
    exponents: [32]f64,
    gain_step: f32,
    gain_base: f64,
    scale: f32,
};

const Image = struct {
    bytes: []const u8,
    sections: []const pe.Section,

    fn at(self: Image, va: u32, len: usize) Error![]const u8 {
        if (va < image_base) return error.UnsupportedBinkDll;
        const off = pe.offsetOf(self.sections, va - image_base) orelse return error.UnsupportedBinkDll;
        if (off + len > self.bytes.len) return error.UnsupportedBinkDll;
        return self.bytes[off..][0..len];
    }
    fn u32At(self: Image, va: u32) Error!u32 {
        return std.mem.readInt(u32, (try self.at(va, 4))[0..4], .little);
    }
};

fn isPermutation(xs: []const u8) bool {
    var seen: u64 = 0;
    for (xs) |x| {
        if (x >= 64) return false;
        seen |= @as(u64, 1) << @intCast(x);
    }
    return xs.len == 64 and seen == std.math.maxInt(u64);
}

pub fn load(arena: std.mem.Allocator, dll: []const u8) (Error || std.mem.Allocator.Error)!Tables {
    const header = pe.parse(arena, dll) catch return error.NotPe;
    if (header.image_base != image_base) return error.UnsupportedBinkDll;
    const img: Image = .{ .bytes = dll, .sections = header.sections };
    var t: Tables = undefined;

    const lengths = try img.at(tree_lengths, 16);
    for (&t.trees, 0..) |*tree, i| {
        const len = lengths[i];
        if (len == 0 or len > 8) return error.UnsupportedBinkDll;
        const table = try img.at(try img.u32At(tree_pointers + 4 * @as(u32, @intCast(i))), @as(usize, 1) << @intCast(len));
        // Every entry uses 1..len bits.
        for (table) |e| if (e >> 4 == 0 or e >> 4 > len) return error.UnsupportedBinkDll;
        tree.* = .{ .max_len = @intCast(len), .table = @splat(0) };
        @memcpy(tree.table[0..table.len], table);
    }
    @memcpy(&t.run_lengths, try img.at(run_lengths_at, 4));
    for (t.run_lengths) |r| if (r == 0 or r % 4 != 0) return error.UnsupportedBinkDll;
    for (&t.run_scans, 0..) |*s, i| {
        @memcpy(s, try img.at(run_scans_at + 64 * @as(u32, @intCast(i)), 64));
        if (!isPermutation(s)) return error.UnsupportedBinkDll;
    }
    inline for (.{ .{ &t.intra_quant, intra_quant_at }, .{ &t.inter_quant, inter_quant_at } }) |q| {
        const raw = try img.at(q[1], 16 * 64 * 4);
        for (q[0], 0..) |*row, i| for (row, 0..) |*v, k| {
            v.* = std.mem.readInt(i32, raw[(i * 64 + k) * 4 ..][0..4], .little);
        };
    }
    t.coef_order = try coefOrder(img);
    t.residue_order = try residueOrder(img);

    const crit = try img.at(crit_freqs_at, 25 * 4);
    for (&t.audio.crit_freqs, 0..) |*f, i| f.* = std.mem.readInt(u32, crit[i * 4 ..][0..4], .little);
    for (t.audio.crit_freqs[1..], t.audio.crit_freqs[0..24]) |a, b| if (a <= b) return error.UnsupportedBinkDll;
    @memcpy(&t.audio.runs, try img.at(audio_runs_at, 16));
    const ex = try img.at(exponents_at, 32 * 8);
    for (&t.audio.exponents, 0..) |*e, i| e.* = @bitCast(std.mem.readInt(u64, ex[i * 8 ..][0..8], .little));
    if (t.audio.exponents[23] != 1.0) return error.UnsupportedBinkDll;
    t.audio.gain_step = @bitCast(try img.u32At(gain_step_at));
    t.audio.gain_base = @bitCast(std.mem.readInt(u64, (try img.at(gain_base_at, 8))[0..8], .little));
    t.audio.scale = @bitCast(try img.u32At(scale_at));
    if (t.audio.gain_base != 10 or t.audio.scale != 2) return error.UnsupportedBinkDll;
    return t;
}

/// The coefficient copy at the end of the coefficient reader: loads of
/// [esp + d] (the scan-ordered buffer starts at esp + 0x30 at the start
/// of the copy; pops move esp) stored to [eax + d] (coefficients).
fn coefOrder(img: Image) Error![64]u8 {
    const code = try img.at(coef_copy_at, coef_copy_end - coef_copy_at);
    var order: [64]u8 = @splat(0xff);
    order[0] = 0;
    var regs: [8]?u32 = @splat(null); // esp offset loaded into each register
    var shift: u32 = 0; // bytes popped so far
    var i: usize = 0;
    while (i < code.len) {
        var word = false;
        if (code[i] == 0x66) {
            word = true;
            i += 1;
        }
        const op = code[i];
        if (op >= 0x58 and op <= 0x5f) { // pop r32
            shift += 4;
            i += 1;
            continue;
        }
        if (i + 1 >= code.len) return error.UnsupportedBinkDll;
        const modrm = code[i + 1];
        const mod = modrm >> 6;
        const reg: u3 = @intCast((modrm >> 3) & 7);
        const rm = modrm & 7;
        if (op == 0x8b and rm == 4) { // mov r, [esp + disp]
            if (code[i + 2] != 0x24) return error.UnsupportedBinkDll;
            const disp: u32 = switch (mod) {
                1 => code[i + 3],
                2 => std.mem.readInt(u32, code[i + 3 ..][0..4], .little),
                else => return error.UnsupportedBinkDll,
            };
            regs[reg] = disp + shift;
            i += if (mod == 1) 4 else 7;
        } else if (op == 0x89 and rm == 0) { // mov [eax + disp8], r
            const disp: u32 = switch (mod) {
                0 => 0,
                1 => code[i + 2],
                else => return error.UnsupportedBinkDll,
            };
            if (regs[reg]) |src| {
                const n: u32 = if (word) 1 else 2;
                for (0..n) |k| {
                    if (src < 0x30) return error.UnsupportedBinkDll;
                    const from = (src - 0x30) / 2 + k;
                    const to = disp / 2 + k;
                    if (from >= 64 or to >= 64) return error.UnsupportedBinkDll;
                    order[from] = @intCast(to);
                }
            }
            i += if (mod == 1) 3 else 2;
        } else return error.UnsupportedBinkDll;
    }
    if (!isPermutation(&order)) return error.UnsupportedBinkDll;
    return order;
}

/// The residue adds: each pixel byte loaded from [eax + d] (prediction,
/// raster order) gets a residue byte from the stack buffer added, either
/// directly ([esp + d]) or through a register loaded earlier. Offsets are
/// tracked from the function's entry esp; the residue buffer is the 64
/// bytes below it.
fn residueOrder(img: Image) Error![64]u8 {
    const code = try img.at(residue_add_at, residue_add_end - residue_add_at);
    var order: [64]u8 = @splat(0xff);
    var esp: i32 = 0;
    // Per 8-bit register: prediction index loaded, residue offset added.
    var pred: [8]?u8 = @splat(null);
    var res: [8]?i32 = @splat(null);
    var loaded: [8]?i32 = @splat(null); // residue byte loaded into r8
    var i: usize = 0;
    while (i < code.len) {
        const op = code[i];
        switch (op) {
            0x50...0x57 => {
                esp -= 4;
                i += 1;
                continue;
            },
            0x58...0x5f => {
                esp += 4;
                i += 1;
                continue;
            },
            0xe8 => {
                i += 5;
                continue;
            },
            0xc2, 0xc3 => break,
            0x83 => { // add/sub esp, imm8
                const modrm = code[i + 1];
                const imm: i32 = @as(i8, @bitCast(code[i + 2]));
                if (modrm == 0xec) esp -= imm else if (modrm == 0xc4) esp += imm else return error.UnsupportedBinkDll;
                i += 3;
                continue;
            },
            else => {},
        }
        if (i + 1 >= code.len) return error.UnsupportedBinkDll;
        const modrm = code[i + 1];
        const mod = modrm >> 6;
        const reg: u3 = @intCast((modrm >> 3) & 7);
        const rm = modrm & 7;
        // Operand length and displacement.
        var len: usize = 2;
        var disp: i32 = 0;
        var sib: ?u8 = null;
        if (mod != 3 and rm == 4) {
            sib = code[i + 2];
            len += 1;
        }
        switch (mod) {
            1 => {
                disp = @as(i8, @bitCast(code[i + len]));
                len += 1;
            },
            2 => {
                disp = @bitCast(std.mem.readInt(u32, code[i + len ..][0..4], .little));
                len += 4;
            },
            else => {},
        }
        const esp_based = sib != null and sib.? == 0x24;
        switch (op) {
            0x8a => { // mov r8, m8
                if (esp_based) {
                    loaded[reg] = esp + disp;
                } else if (mod != 3 and rm == 0) { // [eax + d]: prediction
                    if (disp < 0 or disp >= 64) return error.UnsupportedBinkDll;
                    pred[reg] = @intCast(disp);
                    res[reg] = null;
                }
            },
            0x02 => { // add r8, m8 / r8
                if (mod == 3) {
                    res[reg] = loaded[rm];
                } else if (esp_based) res[reg] = esp + disp;
            },
            0x88 => { // mov m8, r8: the pixel is done
                if (pred[reg]) |p| {
                    const r = res[reg] orelse return error.UnsupportedBinkDll;
                    const k = r + 64;
                    if (k < 0 or k >= 64) return error.UnsupportedBinkDll;
                    order[@intCast(k)] = p;
                    pred[reg] = null;
                }
            },
            0x8b, 0x03, 0x8d => {}, // pointer arithmetic
            else => return error.UnsupportedBinkDll,
        }
        i += len;
    }
    if (!isPermutation(&order)) return error.UnsupportedBinkDll;
    return order;
}
