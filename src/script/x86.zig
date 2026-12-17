//! A 32-bit x86 interpreter for the mission script DLLs.
//!
//! It covers what the missions' compiler (MSVC 6) emits: the integer
//! instruction set in 32-bit flat mode (with 16-bit operands), the string
//! instructions with their REP prefixes, and the x87 floating-point unit
//! (kept in f64; 80-bit loads and stores are converted). There are no
//! segments except FS, whose base points at a thread block the host sets
//! up, and no privileged instructions.
//!
//! Guest memory is one flat block (`Memory`); addresses outside it fault.
//! Calls into the host use traps: addresses at or above `trap_base` are
//! never executed, `run` stops there and reports which trap was reached,
//! and the host handles it (reads the arguments from the guest stack, sets
//! EAX or ST0, pops the return address and continues).

const std = @import("std");

pub const Fault = error{ BadAddress, InvalidOpcode, DivideError, Breakpoint, Halted };

/// Guest addresses from here up are traps (host functions).
pub const trap_base: u32 = 0xFFFF_0000;

pub const Memory = struct {
    /// Guest address of `bytes[0]`.
    base: u32,
    bytes: []u8,

    pub fn contains(self: *const Memory, addr: u32, len: u32) bool {
        const off = addr -% self.base;
        return addr >= self.base and @as(u64, off) + len <= self.bytes.len;
    }

    pub fn slice(self: *const Memory, addr: u32, len: u32) Fault![]u8 {
        if (!self.contains(addr, len)) return error.BadAddress;
        const off = addr - self.base;
        return self.bytes[off..][0..len];
    }

    pub fn read(self: *const Memory, comptime T: type, addr: u32) Fault!T {
        const s = try self.slice(addr, @sizeOf(T));
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }

    pub fn write(self: *const Memory, comptime T: type, addr: u32, v: T) Fault!void {
        const s = try self.slice(addr, @sizeOf(T));
        std.mem.writeInt(T, s[0..@sizeOf(T)], v, .little);
    }

    /// A NUL-terminated string at `addr` (without the NUL).
    pub fn cstr(self: *const Memory, addr: u32) Fault![]const u8 {
        if (!self.contains(addr, 1)) return error.BadAddress;
        const rest = self.bytes[addr - self.base ..];
        const n = std.mem.indexOfScalar(u8, rest, 0) orelse return error.BadAddress;
        return rest[0..n];
    }
};

// Flags.
pub const CF: u32 = 1 << 0;
pub const PF: u32 = 1 << 2;
pub const AF: u32 = 1 << 4;
pub const ZF: u32 = 1 << 6;
pub const SF: u32 = 1 << 7;
pub const DF: u32 = 1 << 10;
pub const OF: u32 = 1 << 11;
const arith_flags = CF | PF | AF | ZF | SF | OF;

pub const EAX = 0;
pub const ECX = 1;
pub const EDX = 2;
pub const EBX = 3;
pub const ESP = 4;
pub const EBP = 5;
pub const ESI = 6;
pub const EDI = 7;

pub const Stop = union(enum) {
    /// Reached trap `n` (guest address trap_base + n).
    trap: u32,
    /// The step budget ran out.
    budget,
};

const Rm = union(enum) { reg: u3, mem: u32 };

fn maskOf(sz: u8) u32 {
    return switch (sz) {
        1 => 0xff,
        2 => 0xffff,
        else => 0xffff_ffff,
    };
}

fn signOf(sz: u8) u32 {
    return switch (sz) {
        1 => 0x80,
        2 => 0x8000,
        else => 0x8000_0000,
    };
}

fn signExtend(v: u32, sz: u8) u32 {
    return switch (sz) {
        1 => @bitCast(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(v)))))),
        2 => @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(v)))))),
        else => v,
    };
}

pub const Cpu = struct {
    regs: [8]u32 = @splat(0),
    eip: u32 = 0,
    flags: u32 = 0x202,
    /// Base of the FS segment (the thread information block).
    fs_base: u32 = 0,
    mem: *Memory,
    /// Instructions executed so far.
    steps: u64 = 0,
    /// Called with each CALL's target (development tools: call graphs).
    on_call: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque, u32) void } = null,

    // x87
    st: [8]f64 = @splat(0),
    top: u3 = 0,
    /// Bit i set: physical register i is empty.
    empty: u8 = 0xff,
    fpu_cw: u16 = 0x037f,
    /// Condition codes C0..C3 (bits 8, 9, 10, 14) and exception bits;
    /// TOP is merged in when read.
    fpu_sw: u16 = 0,

    // Decoding state of the current instruction.
    opsize16: bool = false,
    seg_fs: bool = false,
    rep: u8 = 0,

    pub fn init(mem: *Memory) Cpu {
        return .{ .mem = mem };
    }

    // ------------------------------------------------------------ helpers

    pub fn push(self: *Cpu, v: u32) Fault!void {
        self.regs[ESP] -%= 4;
        try self.mem.write(u32, self.regs[ESP], v);
    }

    pub fn pop(self: *Cpu) Fault!u32 {
        const v = try self.mem.read(u32, self.regs[ESP]);
        self.regs[ESP] +%= 4;
        return v;
    }

    /// The n-th 32-bit argument of a function just called (above the
    /// return address).
    pub fn arg(self: *const Cpu, n: u32) Fault!u32 {
        return self.mem.read(u32, self.regs[ESP] +% 4 +% n * 4);
    }

    /// Returns from a trap: pops the return address and `arg_bytes` of
    /// arguments (stdcall/thiscall; 0 for cdecl).
    pub fn ret(self: *Cpu, arg_bytes: u32) Fault!void {
        self.eip = try self.pop();
        self.regs[ESP] +%= arg_bytes;
    }

    /// Sets up a call of `addr` with `args` (pushed right to left) that
    /// returns to trap `return_trap`.
    pub fn call(self: *Cpu, addr: u32, args: []const u32, return_trap: u32) Fault!void {
        var i = args.len;
        while (i > 0) {
            i -= 1;
            try self.push(args[i]);
        }
        try self.push(trap_base + return_trap);
        self.eip = addr;
    }

    fn fetch8(self: *Cpu) Fault!u8 {
        const v = try self.mem.read(u8, self.eip);
        self.eip +%= 1;
        return v;
    }

    fn fetch16(self: *Cpu) Fault!u16 {
        const v = try self.mem.read(u16, self.eip);
        self.eip +%= 2;
        return v;
    }

    fn fetch32(self: *Cpu) Fault!u32 {
        const v = try self.mem.read(u32, self.eip);
        self.eip +%= 4;
        return v;
    }

    fn fetchImm(self: *Cpu, sz: u8) Fault!u32 {
        return switch (sz) {
            1 => try self.fetch8(),
            2 => try self.fetch16(),
            else => try self.fetch32(),
        };
    }

    fn opsz(self: *const Cpu) u8 {
        return if (self.opsize16) 2 else 4;
    }

    fn getReg(self: *const Cpu, r: u3, sz: u8) u32 {
        return switch (sz) {
            1 => if (r < 4) self.regs[r] & 0xff else (self.regs[r - 4] >> 8) & 0xff,
            2 => self.regs[r] & 0xffff,
            else => self.regs[r],
        };
    }

    fn setReg(self: *Cpu, r: u3, sz: u8, v: u32) void {
        switch (sz) {
            1 => if (r < 4) {
                self.regs[r] = (self.regs[r] & 0xffff_ff00) | (v & 0xff);
            } else {
                self.regs[r - 4] = (self.regs[r - 4] & 0xffff_00ff) | ((v & 0xff) << 8);
            },
            2 => self.regs[r] = (self.regs[r] & 0xffff_0000) | (v & 0xffff),
            else => self.regs[r] = v,
        }
    }

    fn segAddr(self: *const Cpu, a: u32) u32 {
        return if (self.seg_fs) a +% self.fs_base else a;
    }

    fn modrm(self: *Cpu) Fault!struct { reg: u3, rm: Rm } {
        const b = try self.fetch8();
        const mod = b >> 6;
        const reg: u3 = @truncate(b >> 3);
        const rm: u3 = @truncate(b);
        if (mod == 3) return .{ .reg = reg, .rm = .{ .reg = rm } };
        var addr: u32 = 0;
        if (rm == 4) {
            const sib = try self.fetch8();
            const scale: u5 = @truncate(sib >> 6);
            const index: u3 = @truncate(sib >> 3);
            const base: u3 = @truncate(sib);
            if (index != 4) addr = self.regs[index] << scale;
            if (base == 5 and mod == 0) {
                addr +%= try self.fetch32();
            } else addr +%= self.regs[base];
        } else if (rm == 5 and mod == 0) {
            addr = try self.fetch32();
        } else addr = self.regs[rm];
        switch (mod) {
            1 => addr +%= signExtend(try self.fetch8(), 1),
            2 => addr +%= try self.fetch32(),
            else => {},
        }
        return .{ .reg = reg, .rm = .{ .mem = self.segAddr(addr) } };
    }

    fn readRm(self: *Cpu, rm: Rm, sz: u8) Fault!u32 {
        return switch (rm) {
            .reg => |r| self.getReg(r, sz),
            .mem => |a| switch (sz) {
                1 => try self.mem.read(u8, a),
                2 => try self.mem.read(u16, a),
                else => try self.mem.read(u32, a),
            },
        };
    }

    fn writeRm(self: *Cpu, rm: Rm, sz: u8, v: u32) Fault!void {
        switch (rm) {
            .reg => |r| self.setReg(r, sz, v),
            .mem => |a| switch (sz) {
                1 => try self.mem.write(u8, a, @truncate(v)),
                2 => try self.mem.write(u16, a, @truncate(v)),
                else => try self.mem.write(u32, a, v),
            },
        }
    }

    fn setFlag(self: *Cpu, f: u32, on: bool) void {
        if (on) self.flags |= f else self.flags &= ~f;
    }

    fn flag(self: *const Cpu, f: u32) bool {
        return self.flags & f != 0;
    }

    fn setSZP(self: *Cpu, r: u32, sz: u8) void {
        self.setFlag(ZF, r & maskOf(sz) == 0);
        self.setFlag(SF, r & signOf(sz) != 0);
        self.setFlag(PF, @popCount(@as(u8, @truncate(r))) % 2 == 0);
    }

    /// The eight ALU operations (add or adc sbb and sub xor cmp); returns
    /// the result (cmp: the difference, not stored by the caller).
    fn alu(self: *Cpu, op: u3, a_in: u32, b_in: u32, sz: u8) u32 {
        const m = maskOf(sz);
        const sign = signOf(sz);
        const a = a_in & m;
        const b = b_in & m;
        var r: u32 = 0;
        switch (op) {
            0, 2 => {
                const c: u64 = if (op == 2 and self.flag(CF)) 1 else 0;
                const sum = @as(u64, a) + b + c;
                r = @as(u32, @truncate(sum)) & m;
                self.setFlag(CF, sum > m);
                self.setFlag(OF, (a ^ r) & (b ^ r) & sign != 0);
                self.setFlag(AF, (a ^ b ^ r) & 0x10 != 0);
            },
            3, 5, 7 => {
                const c: u64 = if (op == 3 and self.flag(CF)) 1 else 0;
                r = (a -% b -% @as(u32, @truncate(c))) & m;
                self.setFlag(CF, @as(u64, a) < @as(u64, b) + c);
                self.setFlag(OF, (a ^ b) & (a ^ r) & sign != 0);
                self.setFlag(AF, (a ^ b ^ r) & 0x10 != 0);
            },
            1, 4, 6 => {
                r = switch (op) {
                    1 => a | b,
                    4 => a & b,
                    else => a ^ b,
                };
                self.setFlag(CF, false);
                self.setFlag(OF, false);
                self.setFlag(AF, false);
            },
        }
        self.setSZP(r, sz);
        return r;
    }

    fn incDec(self: *Cpu, v: u32, sz: u8, dec: bool) u32 {
        const cf = self.flag(CF);
        const r = self.alu(if (dec) 5 else 0, v, 1, sz);
        self.setFlag(CF, cf);
        return r;
    }

    fn cond(self: *const Cpu, cc: u4) bool {
        const r = switch (cc >> 1) {
            0 => self.flag(OF),
            1 => self.flag(CF),
            2 => self.flag(ZF),
            3 => self.flag(CF) or self.flag(ZF),
            4 => self.flag(SF),
            5 => self.flag(PF),
            6 => self.flag(SF) != self.flag(OF),
            else => self.flag(ZF) or (self.flag(SF) != self.flag(OF)),
        };
        return if (cc & 1 != 0) !r else r;
    }

    fn shift(self: *Cpu, op: u3, v_in: u32, count_in: u32, sz: u8) u32 {
        const bits: u32 = @as(u32, sz) * 8;
        const m = maskOf(sz);
        const sign = signOf(sz);
        var v = v_in & m;
        const count = count_in & 31;
        if (count == 0) return v;
        switch (op) {
            0, 1, 2, 3 => {
                // rol, ror, rcl, rcr: bit by bit (counts are small).
                var cf = self.flag(CF);
                var n = count;
                if (op < 2) n %= bits;
                var i: u32 = 0;
                while (i < (if (op < 2 and n == 0) 0 else n)) : (i += 1) {
                    switch (op) {
                        0 => {
                            const top_bit = v & sign != 0;
                            v = ((v << 1) | @intFromBool(top_bit)) & m;
                            cf = top_bit;
                        },
                        1 => {
                            const low = v & 1 != 0;
                            v = (v >> 1) | (if (low) sign else 0);
                            cf = low;
                        },
                        2 => {
                            const top_bit = v & sign != 0;
                            v = ((v << 1) | @intFromBool(cf)) & m;
                            cf = top_bit;
                        },
                        else => {
                            const low = v & 1 != 0;
                            v = (v >> 1) | (if (cf) sign else 0);
                            cf = low;
                        },
                    }
                }
                if (op == 0 and n == 0) cf = v & 1 != 0;
                if (op == 1 and n == 0) cf = v & sign != 0;
                self.setFlag(CF, cf);
                const msb = v & sign != 0;
                const msb2 = v & (sign >> 1) != 0;
                self.setFlag(OF, switch (op) {
                    0, 2 => msb != cf,
                    else => msb != msb2,
                });
                return v;
            },
            4, 6 => {
                const wide = @as(u64, v) << @intCast(count);
                const r: u32 = @as(u32, @truncate(wide)) & m;
                self.setFlag(CF, count <= bits and (wide >> @intCast(bits)) & 1 != 0);
                self.setFlag(OF, (r & sign != 0) != self.flag(CF));
                self.setSZP(r, sz);
                return r;
            },
            5 => {
                const r = if (count >= 32) 0 else v >> @intCast(count);
                self.setFlag(CF, count <= bits and (v >> @intCast(count - 1)) & 1 != 0);
                self.setFlag(OF, v & sign != 0);
                self.setSZP(r, sz);
                return r;
            },
            7 => {
                const sv: i32 = @bitCast(signExtend(v, sz));
                const c: u5 = @intCast(@min(count, 31));
                const r: u32 = @as(u32, @bitCast(sv >> c)) & m;
                self.setFlag(CF, (@as(u32, @bitCast(sv >> @intCast(@min(count - 1, 31))))) & 1 != 0);
                self.setFlag(OF, false);
                self.setSZP(r, sz);
                return r;
            },
        }
    }

    // ------------------------------------------------------------ x87

    fn stIndex(self: *const Cpu, i: u3) u3 {
        return self.top +% i;
    }

    pub fn st0(self: *const Cpu) f64 {
        return self.st[self.top];
    }

    fn sti(self: *const Cpu, i: u3) f64 {
        return self.st[self.stIndex(i)];
    }

    fn setSti(self: *Cpu, i: u3, v: f64) void {
        self.st[self.stIndex(i)] = v;
    }

    pub fn fpush(self: *Cpu, v: f64) void {
        self.top -%= 1;
        self.st[self.top] = v;
        self.empty &= ~(@as(u8, 1) << self.top);
    }

    pub fn fpop(self: *Cpu) f64 {
        const v = self.st[self.top];
        self.empty |= @as(u8, 1) << self.top;
        self.top +%= 1;
        return v;
    }

    fn fstatus(self: *const Cpu) u16 {
        return (self.fpu_sw & ~@as(u16, 0x3800)) | (@as(u16, self.top) << 11);
    }

    fn fcompare(self: *Cpu, a: f64, b: f64) void {
        var sw = self.fpu_sw & ~@as(u16, 0x4500);
        if (std.math.isNan(a) or std.math.isNan(b)) {
            sw |= 0x4500;
        } else if (a < b) {
            sw |= 0x0100;
        } else if (a == b) {
            sw |= 0x4000;
        }
        self.fpu_sw = sw;
    }

    fn round(self: *const Cpu, v: f64) f64 {
        return switch ((self.fpu_cw >> 10) & 3) {
            0 => @round(v) - (if (@abs(v - @trunc(v)) == 0.5 and @mod(@round(v), 2) != 0) std.math.sign(v) else 0),
            1 => @floor(v),
            2 => @ceil(v),
            else => @trunc(v),
        };
    }

    fn toInt(self: *const Cpu, comptime T: type, v: f64) T {
        const r = self.round(v);
        if (std.math.isNan(r) or r >= @as(f64, @floatFromInt(std.math.maxInt(T))) + 1 or r < @as(f64, @floatFromInt(std.math.minInt(T))))
            return std.math.minInt(T);
        return @intFromFloat(r);
    }

    fn readF80(self: *Cpu, a: u32) Fault!f64 {
        const mant = try self.mem.read(u64, a);
        const se = try self.mem.read(u16, a + 8);
        const neg = se & 0x8000 != 0;
        const exp: i32 = se & 0x7fff;
        if (exp == 0 and mant == 0) return if (neg) -0.0 else 0.0;
        if (exp == 0x7fff) return if (mant << 1 == 0) (if (neg) -std.math.inf(f64) else std.math.inf(f64)) else std.math.nan(f64);
        const f = @as(f64, @floatFromInt(mant)) * std.math.pow(f64, 2, @floatFromInt(exp - 16383 - 63));
        return if (neg) -f else f;
    }

    fn writeF80(self: *Cpu, a: u32, v: f64) Fault!void {
        var mant: u64 = 0;
        var se: u16 = if (std.math.signbit(v)) 0x8000 else 0;
        if (std.math.isNan(v)) {
            mant = 0xC000_0000_0000_0000;
            se |= 0x7fff;
        } else if (std.math.isInf(v)) {
            mant = 0x8000_0000_0000_0000;
            se |= 0x7fff;
        } else if (v != 0) {
            const fr = std.math.frexp(@abs(v));
            // v = fr.significand * 2^fr.exponent, significand in [0.5, 1).
            mant = @intFromFloat(fr.significand * 18446744073709551616.0);
            se |= @intCast(fr.exponent - 1 + 16383);
        }
        try self.mem.write(u64, a, mant);
        try self.mem.write(u16, a + 8, se);
    }

    fn fpuArith(self: *Cpu, op: u3, a: f64, b: f64) ?f64 {
        return switch (op) {
            0 => a + b,
            1 => a * b,
            2, 3 => blk: {
                self.fcompare(a, b);
                break :blk null;
            },
            4 => a - b,
            5 => b - a,
            6 => a / b,
            7 => b / a,
        };
    }

    fn fpu(self: *Cpu, op: u8) Fault!void {
        const m = try self.modrm();
        const r = m.reg;
        switch (m.rm) {
            .mem => |a| switch (op) {
                0xD8, 0xDC, 0xDA, 0xDE => {
                    const v: f64 = switch (op) {
                        0xD8 => @floatCast(@as(f32, @bitCast(try self.mem.read(u32, a)))),
                        0xDC => @bitCast(try self.mem.read(u64, a)),
                        0xDA => @floatFromInt(@as(i32, @bitCast(try self.mem.read(u32, a)))),
                        else => @floatFromInt(@as(i16, @bitCast(try self.mem.read(u16, a)))),
                    };
                    if (self.fpuArith(r, self.st0(), v)) |res| self.setSti(0, res);
                    if (r == 3) _ = self.fpop();
                },
                0xD9 => switch (r) {
                    0 => self.fpush(@floatCast(@as(f32, @bitCast(try self.mem.read(u32, a))))),
                    2 => try self.mem.write(u32, a, @bitCast(@as(f32, @floatCast(self.st0())))),
                    3 => try self.mem.write(u32, a, @bitCast(@as(f32, @floatCast(self.fpop())))),
                    4 => {}, // fldenv
                    5 => self.fpu_cw = try self.mem.read(u16, a),
                    6 => { // fnstenv (28 bytes)
                        try self.mem.write(u32, a, self.fpu_cw);
                        try self.mem.write(u32, a + 4, self.fstatus());
                        try self.mem.write(u32, a + 8, 0);
                    },
                    7 => try self.mem.write(u16, a, self.fpu_cw),
                    else => return error.InvalidOpcode,
                },
                0xDB => switch (r) {
                    0 => self.fpush(@floatFromInt(@as(i32, @bitCast(try self.mem.read(u32, a))))),
                    1 => try self.mem.write(u32, a, @bitCast(@as(i32, @intFromFloat(std.math.clamp(@trunc(self.fpop()), -2147483648.0, 2147483647.0))))),
                    2 => try self.mem.write(u32, a, @bitCast(self.toInt(i32, self.st0()))),
                    3 => try self.mem.write(u32, a, @bitCast(self.toInt(i32, self.fpop()))),
                    5 => self.fpush(try self.readF80(a)),
                    7 => try self.writeF80(a, self.fpop()),
                    else => return error.InvalidOpcode,
                },
                0xDD => switch (r) {
                    0 => self.fpush(@bitCast(try self.mem.read(u64, a))),
                    1 => try self.mem.write(u64, a, @bitCast(@as(i64, @intFromFloat(std.math.clamp(@trunc(self.fpop()), -9.2e18, 9.2e18))))),
                    2 => try self.mem.write(u64, a, @bitCast(self.st0())),
                    3 => try self.mem.write(u64, a, @bitCast(self.fpop())),
                    4 => {}, // frstor
                    6 => { // fnsave: environment then registers; then fninit
                        try self.mem.write(u32, a, self.fpu_cw);
                        try self.mem.write(u32, a + 4, self.fstatus());
                        self.finit();
                    },
                    7 => try self.mem.write(u16, a, self.fstatus()),
                    else => return error.InvalidOpcode,
                },
                0xDF => switch (r) {
                    0 => self.fpush(@floatFromInt(@as(i16, @bitCast(try self.mem.read(u16, a))))),
                    2 => try self.mem.write(u16, a, @bitCast(self.toInt(i16, self.st0()))),
                    3 => try self.mem.write(u16, a, @bitCast(self.toInt(i16, self.fpop()))),
                    5 => self.fpush(@floatFromInt(@as(i64, @bitCast(try self.mem.read(u64, a))))),
                    7 => try self.mem.write(u64, a, @bitCast(self.toInt(i64, self.fpop()))),
                    else => return error.InvalidOpcode,
                },
                else => return error.InvalidOpcode,
            },
            .reg => |i| switch (op) {
                0xD8 => {
                    if (self.fpuArith(r, self.st0(), self.sti(i))) |res| self.setSti(0, res);
                    if (r == 3) _ = self.fpop();
                },
                0xDC, 0xDE => {
                    // st(i) = st(i) op st0 (sub/div reversed in meaning).
                    const rr: u3 = switch (r) {
                        4 => 5,
                        5 => 4,
                        6 => 7,
                        7 => 6,
                        else => r,
                    };
                    if (op == 0xDE and r == 3) { // fcompp
                        self.fcompare(self.st0(), self.sti(1));
                        _ = self.fpop();
                        _ = self.fpop();
                        return;
                    }
                    if (self.fpuArith(rr, self.sti(i), self.st0())) |res| self.setSti(i, res) else if (r == 3) _ = self.fpop();
                    if (op == 0xDE) _ = self.fpop();
                },
                0xD9 => switch (r) {
                    0 => self.fpush(self.sti(i)),
                    1 => {
                        const t = self.sti(i);
                        self.setSti(i, self.st0());
                        self.setSti(0, t);
                    },
                    2 => {}, // fnop
                    4 => switch (i) {
                        0 => self.setSti(0, -self.st0()),
                        1 => self.setSti(0, @abs(self.st0())),
                        4 => self.fcompare(self.st0(), 0),
                        5 => { // fxam
                            const v = self.st0();
                            var sw = self.fpu_sw & ~@as(u16, 0x4700);
                            if (std.math.signbit(v)) sw |= 0x0200;
                            if (self.empty & (@as(u8, 1) << self.top) != 0) {
                                sw |= 0x4100;
                            } else if (std.math.isNan(v)) {
                                sw |= 0x0100;
                            } else if (std.math.isInf(v)) {
                                sw |= 0x0500;
                            } else if (v == 0) {
                                sw |= 0x4000;
                            } else sw |= 0x0400;
                            self.fpu_sw = sw;
                        },
                        else => return error.InvalidOpcode,
                    },
                    5 => self.fpush(switch (i) {
                        0 => 1.0,
                        1 => std.math.log2(10.0),
                        2 => std.math.log2e,
                        3 => std.math.pi,
                        4 => std.math.log10(2.0),
                        5 => std.math.ln2,
                        6 => 0.0,
                        else => return error.InvalidOpcode,
                    }),
                    6 => switch (i) {
                        0 => self.setSti(0, std.math.pow(f64, 2, self.st0()) - 1), // f2xm1
                        1 => { // fyl2x
                            const x = self.fpop();
                            self.setSti(0, self.st0() * std.math.log2(x));
                        },
                        2 => { // fptan
                            self.setSti(0, @tan(self.st0()));
                            self.fpush(1.0);
                        },
                        3 => { // fpatan
                            const x = self.fpop();
                            self.setSti(0, std.math.atan2(self.st0(), x));
                        },
                        5 => self.fprem(true), // fprem1
                        6 => self.top -%= 1, // fdecstp
                        7 => self.top +%= 1, // fincstp
                        else => return error.InvalidOpcode,
                    },
                    7 => switch (i) {
                        0 => self.fprem(false),
                        1 => { // fyl2xp1
                            const x = self.fpop();
                            self.setSti(0, self.st0() * std.math.log2(x + 1));
                        },
                        2 => self.setSti(0, @sqrt(self.st0())),
                        3 => { // fsincos
                            const v = self.st0();
                            self.setSti(0, @sin(v));
                            self.fpush(@cos(v));
                        },
                        4 => self.setSti(0, self.round(self.st0())),
                        5 => self.setSti(0, self.st0() * std.math.pow(f64, 2, @trunc(self.sti(1)))),
                        6 => self.setSti(0, @sin(self.st0())),
                        7 => self.setSti(0, @cos(self.st0())),
                    },
                    else => return error.InvalidOpcode,
                },
                0xDA => if (r == 5 and i == 1) { // fucompp
                    self.fcompare(self.st0(), self.sti(1));
                    _ = self.fpop();
                    _ = self.fpop();
                } else if (r < 4) { // fcmovb/e/be/u
                    const take = switch (r) {
                        0 => self.flag(CF),
                        1 => self.flag(ZF),
                        2 => self.flag(CF) or self.flag(ZF),
                        else => self.flag(PF),
                    };
                    if (take) self.setSti(0, self.sti(i));
                } else return error.InvalidOpcode,
                0xDB => switch (r) {
                    0, 1, 2, 3 => {
                        const take = switch (r) {
                            0 => !self.flag(CF),
                            1 => !self.flag(ZF),
                            2 => !self.flag(CF) and !self.flag(ZF),
                            else => !self.flag(PF),
                        };
                        if (take) self.setSti(0, self.sti(i));
                    },
                    4 => switch (i) {
                        2 => self.fpu_sw &= 0x7f00, // fnclex
                        3 => self.finit(),
                        else => {},
                    },
                    5, 6 => { // fucomi, fcomi
                        const a0 = self.st0();
                        const b0 = self.sti(i);
                        self.flags &= ~(ZF | PF | CF);
                        if (std.math.isNan(a0) or std.math.isNan(b0)) {
                            self.flags |= ZF | PF | CF;
                        } else if (a0 < b0) {
                            self.flags |= CF;
                        } else if (a0 == b0) self.flags |= ZF;
                    },
                    else => return error.InvalidOpcode,
                },
                0xDD => switch (r) {
                    0 => self.empty |= @as(u8, 1) << self.stIndex(i), // ffree
                    2 => self.setSti(i, self.st0()),
                    3 => {
                        self.setSti(i, self.st0());
                        _ = self.fpop();
                    },
                    4 => self.fcompare(self.st0(), self.sti(i)),
                    5 => {
                        self.fcompare(self.st0(), self.sti(i));
                        _ = self.fpop();
                    },
                    else => return error.InvalidOpcode,
                },
                0xDF => if (r == 4 and i == 0) {
                    self.setReg(EAX, 2, self.fstatus()); // fnstsw ax
                } else if (r == 0) { // ffreep
                    self.empty |= @as(u8, 1) << self.stIndex(i);
                    _ = self.fpop();
                } else if (r == 5 or r == 6) { // fucomip, fcomip
                    const a0 = self.st0();
                    const b0 = self.sti(i);
                    self.flags &= ~(ZF | PF | CF);
                    if (std.math.isNan(a0) or std.math.isNan(b0)) {
                        self.flags |= ZF | PF | CF;
                    } else if (a0 < b0) {
                        self.flags |= CF;
                    } else if (a0 == b0) self.flags |= ZF;
                    _ = self.fpop();
                } else return error.InvalidOpcode,
                else => return error.InvalidOpcode,
            },
        }
    }

    fn fprem(self: *Cpu, nearest: bool) void {
        const q = self.st0() / self.sti(1);
        const n = if (nearest) @round(q) else @trunc(q);
        self.setSti(0, self.st0() - n * self.sti(1));
        self.fpu_sw &= ~@as(u16, 0x0400);
    }

    fn finit(self: *Cpu) void {
        self.fpu_cw = 0x037f;
        self.fpu_sw = 0;
        self.top = 0;
        self.empty = 0xff;
    }

    // ------------------------------------------------------------ strings

    fn stringOp(self: *Cpu, op: u8) Fault!void {
        const sz: u8 = if (op & 1 == 0) 1 else self.opsz();
        const delta: u32 = if (self.flag(DF)) 0 -% @as(u32, sz) else sz;
        const src_seg = self.seg_fs;
        while (true) {
            if (self.rep != 0 and self.regs[ECX] == 0) return;
            const si = if (src_seg) self.regs[ESI] +% self.fs_base else self.regs[ESI];
            const di = self.regs[EDI];
            switch (op & 0xfe) {
                0xA4 => {
                    try self.writeRm(.{ .mem = di }, sz, try self.readRm(.{ .mem = si }, sz));
                    self.regs[ESI] +%= delta;
                    self.regs[EDI] +%= delta;
                },
                0xAA => {
                    try self.writeRm(.{ .mem = di }, sz, self.getReg(EAX, sz));
                    self.regs[EDI] +%= delta;
                },
                0xAC => {
                    self.setReg(EAX, sz, try self.readRm(.{ .mem = si }, sz));
                    self.regs[ESI] +%= delta;
                },
                0xA6 => {
                    _ = self.alu(7, try self.readRm(.{ .mem = si }, sz), try self.readRm(.{ .mem = di }, sz), sz);
                    self.regs[ESI] +%= delta;
                    self.regs[EDI] +%= delta;
                },
                0xAE => {
                    _ = self.alu(7, self.getReg(EAX, sz), try self.readRm(.{ .mem = di }, sz), sz);
                    self.regs[EDI] +%= delta;
                },
                else => return error.InvalidOpcode,
            }
            if (self.rep == 0) return;
            self.regs[ECX] -%= 1;
            const compares = op & 0xfe == 0xA6 or op & 0xfe == 0xAE;
            if (compares) {
                if (self.rep == 0xF3 and !self.flag(ZF)) return;
                if (self.rep == 0xF2 and self.flag(ZF)) return;
            }
        }
    }

    // ------------------------------------------------------------ execution

    /// Runs until a trap is reached or `budget` instructions have run.
    pub fn run(self: *Cpu, budget: u64) Fault!Stop {
        var left = budget;
        while (left > 0) : (left -= 1) {
            if (self.eip >= trap_base) return .{ .trap = self.eip - trap_base };
            try self.step();
        }
        return .budget;
    }

    /// Executes one instruction.
    pub fn step(self: *Cpu) Fault!void {
        self.steps += 1;
        self.opsize16 = false;
        self.seg_fs = false;
        self.rep = 0;
        const start = self.eip;
        errdefer self.eip = start;
        var op = try self.fetch8();
        while (true) : (op = try self.fetch8()) {
            switch (op) {
                0x66 => self.opsize16 = true,
                0x64 => self.seg_fs = true,
                0xF2, 0xF3 => self.rep = op,
                0xF0, 0x26, 0x2E, 0x36, 0x3E, 0x65 => {},
                else => break,
            }
        }
        const osz = self.opsz();
        switch (op) {
            // ALU: op r/m,r | r,r/m | acc,imm
            0x00...0x05, 0x08...0x0D, 0x10...0x15, 0x18...0x1D, 0x20...0x25, 0x28...0x2D, 0x30...0x35, 0x38...0x3D => {
                const alu_op: u3 = @truncate(op >> 3);
                const form = op & 7;
                const sz: u8 = if (form & 1 == 0) 1 else osz;
                switch (form) {
                    0, 1 => {
                        const m = try self.modrm();
                        const r = self.alu(alu_op, try self.readRm(m.rm, sz), self.getReg(m.reg, sz), sz);
                        if (alu_op != 7) try self.writeRm(m.rm, sz, r);
                    },
                    2, 3 => {
                        const m = try self.modrm();
                        const r = self.alu(alu_op, self.getReg(m.reg, sz), try self.readRm(m.rm, sz), sz);
                        if (alu_op != 7) self.setReg(m.reg, sz, r);
                    },
                    else => {
                        const imm = try self.fetchImm(sz);
                        const r = self.alu(alu_op, self.getReg(EAX, sz), imm, sz);
                        if (alu_op != 7) self.setReg(EAX, sz, r);
                    },
                }
            },
            0x0F => try self.twoByte(),
            0x40...0x47 => {
                const r: u3 = @truncate(op);
                self.setReg(r, osz, self.incDec(self.getReg(r, osz), osz, false));
            },
            0x48...0x4F => {
                const r: u3 = @truncate(op);
                self.setReg(r, osz, self.incDec(self.getReg(r, osz), osz, true));
            },
            0x50...0x57 => try self.push(self.regs[@as(u3, @truncate(op))]),
            0x58...0x5F => {
                const v = try self.pop();
                self.regs[@as(u3, @truncate(op))] = v;
            },
            0x60 => {
                const sp = self.regs[ESP];
                for ([_]u3{ 0, 1, 2, 3 }) |r| try self.push(self.regs[r]);
                try self.push(sp);
                for ([_]u3{ 5, 6, 7 }) |r| try self.push(self.regs[r]);
            },
            0x61 => {
                for ([_]u3{ 7, 6, 5 }) |r| self.regs[r] = try self.pop();
                _ = try self.pop();
                for ([_]u3{ 3, 2, 1, 0 }) |r| self.regs[r] = try self.pop();
            },
            0x68 => try self.push(try self.fetch32()),
            0x6A => try self.push(signExtend(try self.fetch8(), 1)),
            0x69, 0x6B => {
                const m = try self.modrm();
                const a = signExtend(try self.readRm(m.rm, osz), osz);
                const b = if (op == 0x69) signExtend(try self.fetchImm(osz), osz) else signExtend(try self.fetch8(), 1);
                self.setReg(m.reg, osz, self.imul2(a, b, osz));
            },
            0x70...0x7F => {
                const d = signExtend(try self.fetch8(), 1);
                if (self.cond(@truncate(op))) self.eip +%= d;
            },
            0x80, 0x81, 0x82, 0x83 => {
                const sz: u8 = if (op == 0x81 or op == 0x83) osz else 1;
                const m = try self.modrm();
                const imm = if (op == 0x81) try self.fetchImm(sz) else signExtend(try self.fetch8(), 1);
                const r = self.alu(m.reg, try self.readRm(m.rm, sz), imm, sz);
                if (m.reg != 7) try self.writeRm(m.rm, sz, r);
            },
            0x84, 0x85 => {
                const sz: u8 = if (op == 0x84) 1 else osz;
                const m = try self.modrm();
                _ = self.alu(4, try self.readRm(m.rm, sz), self.getReg(m.reg, sz), sz);
            },
            0x86, 0x87 => {
                const sz: u8 = if (op == 0x86) 1 else osz;
                const m = try self.modrm();
                const a = try self.readRm(m.rm, sz);
                try self.writeRm(m.rm, sz, self.getReg(m.reg, sz));
                self.setReg(m.reg, sz, a);
            },
            0x88, 0x89 => {
                const sz: u8 = if (op == 0x88) 1 else osz;
                const m = try self.modrm();
                try self.writeRm(m.rm, sz, self.getReg(m.reg, sz));
            },
            0x8A, 0x8B => {
                const sz: u8 = if (op == 0x8A) 1 else osz;
                const m = try self.modrm();
                self.setReg(m.reg, sz, try self.readRm(m.rm, sz));
            },
            0x8D => {
                const fs = self.seg_fs;
                self.seg_fs = false;
                const m = try self.modrm();
                self.seg_fs = fs;
                switch (m.rm) {
                    .mem => |a| self.setReg(m.reg, osz, a),
                    .reg => return error.InvalidOpcode,
                }
            },
            0x8F => {
                const v = try self.pop();
                const m = try self.modrm();
                try self.writeRm(m.rm, 4, v);
            },
            0x90 => {},
            0x91...0x97 => {
                const r: u3 = @truncate(op);
                const t = self.getReg(r, osz);
                self.setReg(r, osz, self.getReg(EAX, osz));
                self.setReg(EAX, osz, t);
            },
            0x98 => if (self.opsize16) self.setReg(EAX, 2, signExtend(self.regs[EAX], 1)) else {
                self.regs[EAX] = signExtend(self.regs[EAX], 2);
            },
            0x99 => if (self.opsize16) {
                self.setReg(EDX, 2, if (self.regs[EAX] & 0x8000 != 0) 0xffff else 0);
            } else {
                self.regs[EDX] = if (self.regs[EAX] & 0x8000_0000 != 0) 0xffff_ffff else 0;
            },
            0x9B => {},
            // push es/cs/ss/ds and pop es/ss/ds: a flat model has no
            // segments to keep, so a selector of 0 goes on the stack and
            // comes off again.
            0x06, 0x0E, 0x16, 0x1E => try self.push(0),
            0x07, 0x17, 0x1F => _ = try self.pop(),
            0x9C => try self.push(self.flags),
            0x9D => self.flags = (try self.pop() & 0x0000_0fd5) | 0x202,
            0x9E => self.flags = (self.flags & ~@as(u32, 0xd5)) | ((self.regs[EAX] >> 8) & 0xd5),
            0x9F => self.setReg(4, 1, (self.flags & 0xd5) | 2),
            0xA0...0xA3 => {
                const sz: u8 = if (op & 1 == 0) 1 else osz;
                const a = self.segAddr(try self.fetch32());
                if (op < 0xA2) self.setReg(EAX, sz, try self.readRm(.{ .mem = a }, sz)) else try self.writeRm(.{ .mem = a }, sz, self.getReg(EAX, sz));
            },
            0xA4...0xA7, 0xAA...0xAF => try self.stringOp(op),
            0xA8, 0xA9 => {
                const sz: u8 = if (op == 0xA8) 1 else osz;
                _ = self.alu(4, self.getReg(EAX, sz), try self.fetchImm(sz), sz);
            },
            0xB0...0xB7 => self.setReg(@truncate(op), 1, try self.fetch8()),
            0xB8...0xBF => self.setReg(@truncate(op), osz, try self.fetchImm(osz)),
            0xC0, 0xC1, 0xD0, 0xD1, 0xD2, 0xD3 => {
                const sz: u8 = if (op & 1 == 0) 1 else osz;
                const m = try self.modrm();
                const count: u32 = switch (op) {
                    0xC0, 0xC1 => try self.fetch8(),
                    0xD0, 0xD1 => 1,
                    else => self.regs[ECX] & 0xff,
                };
                try self.writeRm(m.rm, sz, self.shift(m.reg, try self.readRm(m.rm, sz), count, sz));
            },
            0xC2 => {
                const n = try self.fetch16();
                self.eip = try self.pop();
                self.regs[ESP] +%= n;
            },
            0xC3 => self.eip = try self.pop(),
            0xC6, 0xC7 => {
                const sz: u8 = if (op == 0xC6) 1 else osz;
                const m = try self.modrm();
                try self.writeRm(m.rm, sz, try self.fetchImm(sz));
            },
            0xC8 => {
                const size = try self.fetch16();
                const level = try self.fetch8();
                if (level != 0) return error.InvalidOpcode;
                try self.push(self.regs[EBP]);
                self.regs[EBP] = self.regs[ESP];
                self.regs[ESP] -%= size;
            },
            0xC9 => {
                self.regs[ESP] = self.regs[EBP];
                self.regs[EBP] = try self.pop();
            },
            0xCC => return error.Breakpoint,
            0xD8...0xDF => try self.fpu(op),
            0xE0, 0xE1, 0xE2 => {
                const d = signExtend(try self.fetch8(), 1);
                self.regs[ECX] -%= 1;
                const go = self.regs[ECX] != 0 and switch (op) {
                    0xE0 => !self.flag(ZF),
                    0xE1 => self.flag(ZF),
                    else => true,
                };
                if (go) self.eip +%= d;
            },
            0xE3 => {
                const d = signExtend(try self.fetch8(), 1);
                if (self.regs[ECX] == 0) self.eip +%= d;
            },
            0xE8 => {
                const d = try self.fetch32();
                try self.push(self.eip);
                self.eip +%= d;
                if (self.on_call) |h| h.f(h.ctx, self.eip);
            },
            0xE9 => {
                const d = try self.fetch32();
                self.eip +%= d;
            },
            0xEB => {
                const d = signExtend(try self.fetch8(), 1);
                self.eip +%= d;
            },
            0xF4 => return error.Halted,
            0xF5 => self.flags ^= CF,
            0xF6, 0xF7 => try self.group3(if (op == 0xF6) 1 else osz),
            0xF8 => self.setFlag(CF, false),
            0xF9 => self.setFlag(CF, true),
            0xFA, 0xFB => {},
            0xFC => self.setFlag(DF, false),
            0xFD => self.setFlag(DF, true),
            0xFE => {
                const m = try self.modrm();
                if (m.reg > 1) return error.InvalidOpcode;
                try self.writeRm(m.rm, 1, self.incDec(try self.readRm(m.rm, 1), 1, m.reg == 1));
            },
            0xFF => {
                const m = try self.modrm();
                switch (m.reg) {
                    0, 1 => try self.writeRm(m.rm, osz, self.incDec(try self.readRm(m.rm, osz), osz, m.reg == 1)),
                    2 => {
                        const target = try self.readRm(m.rm, 4);
                        try self.push(self.eip);
                        self.eip = target;
                        if (self.on_call) |h| h.f(h.ctx, target);
                    },
                    4 => self.eip = try self.readRm(m.rm, 4),
                    6 => try self.push(try self.readRm(m.rm, 4)),
                    else => return error.InvalidOpcode,
                }
            },
            else => return error.InvalidOpcode,
        }
    }

    fn imul2(self: *Cpu, a: u32, b: u32, sz: u8) u32 {
        const p = @as(i64, @as(i32, @bitCast(a))) * @as(i64, @as(i32, @bitCast(b)));
        const r: u32 = @as(u32, @truncate(@as(u64, @bitCast(p)))) & maskOf(sz);
        const over = @as(i64, @as(i32, @bitCast(signExtend(r, sz)))) != p;
        self.setFlag(CF, over);
        self.setFlag(OF, over);
        self.setSZP(r, sz);
        return r;
    }

    fn group3(self: *Cpu, sz: u8) Fault!void {
        const m = try self.modrm();
        const v = try self.readRm(m.rm, sz);
        const mask = maskOf(sz);
        switch (m.reg) {
            0, 1 => _ = self.alu(4, v, try self.fetchImm(sz), sz),
            2 => try self.writeRm(m.rm, sz, ~v & mask),
            3 => {
                const r = self.alu(5, 0, v, sz);
                self.setFlag(CF, v & mask != 0);
                try self.writeRm(m.rm, sz, r);
            },
            4, 5 => {
                // mul / imul: AL*r -> AX, AX*r -> DX:AX, EAX*r -> EDX:EAX.
                const a = self.getReg(EAX, sz);
                var hi: u32 = 0;
                var lo: u32 = 0;
                var over = false;
                if (m.reg == 4) {
                    const p = @as(u64, a) * v;
                    lo = @as(u32, @truncate(p)) & mask;
                    hi = @as(u32, @truncate(p >> @intCast(sz * 8))) & mask;
                    over = hi != 0;
                } else {
                    const p = @as(i64, @as(i32, @bitCast(signExtend(a, sz)))) * @as(i64, @as(i32, @bitCast(signExtend(v, sz))));
                    const up: u64 = @bitCast(p);
                    lo = @as(u32, @truncate(up)) & mask;
                    hi = @as(u32, @truncate(up >> @intCast(sz * 8))) & mask;
                    over = @as(i64, @as(i32, @bitCast(signExtend(lo, sz)))) != p;
                }
                if (sz == 1) {
                    self.setReg(EAX, 2, lo | (hi << 8));
                } else {
                    self.setReg(EAX, sz, lo);
                    self.setReg(EDX, sz, hi);
                }
                self.setFlag(CF, over);
                self.setFlag(OF, over);
            },
            6, 7 => {
                if (v & mask == 0) return error.DivideError;
                const bits: u6 = @intCast(sz * 8);
                const num: u64 = if (sz == 1) self.regs[EAX] & 0xffff else (@as(u64, self.getReg(EDX, sz)) << bits) | self.getReg(EAX, sz);
                var q: u64 = 0;
                var r: u64 = 0;
                if (m.reg == 6) {
                    q = num / v;
                    r = num % v;
                    if (q > mask) return error.DivideError;
                } else {
                    const sn: i64 = if (sz == 4) @bitCast(num) else if (sz == 2) @as(i32, @bitCast(@as(u32, @truncate(num)))) else @as(i16, @bitCast(@as(u16, @truncate(num))));
                    const sd: i64 = @as(i32, @bitCast(signExtend(v, sz)));
                    const sq = @divTrunc(sn, sd);
                    const sr = @rem(sn, sd);
                    const lim: i64 = @as(i64, 1) << (bits - 1);
                    if (sq >= lim or sq < -lim) return error.DivideError;
                    q = @bitCast(sq);
                    r = @bitCast(sr);
                }
                const qm: u32 = @as(u32, @truncate(q)) & mask;
                const rm: u32 = @as(u32, @truncate(r)) & mask;
                if (sz == 1) {
                    self.setReg(EAX, 2, qm | (rm << 8));
                } else {
                    self.setReg(EAX, sz, qm);
                    self.setReg(EDX, sz, rm);
                }
            },
        }
    }

    fn twoByte(self: *Cpu) Fault!void {
        const op = try self.fetch8();
        const osz = self.opsz();
        switch (op) {
            0x31 => { // rdtsc: a steady count
                self.regs[EAX] = @truncate(self.steps);
                self.regs[EDX] = @truncate(self.steps >> 32);
            },
            0xA2 => { // cpuid: a plain 386-class answer
                self.regs[EAX] = 0;
                self.regs[EBX] = 0;
                self.regs[ECX] = 0;
                self.regs[EDX] = 0;
            },
            0x40...0x4F => {
                const m = try self.modrm();
                const v = try self.readRm(m.rm, osz);
                if (self.cond(@truncate(op))) self.setReg(m.reg, osz, v);
            },
            0x80...0x8F => {
                const d = try self.fetch32();
                if (self.cond(@truncate(op))) self.eip +%= d;
            },
            0x90...0x9F => {
                const m = try self.modrm();
                try self.writeRm(m.rm, 1, @intFromBool(self.cond(@truncate(op))));
            },
            0xA3, 0xAB, 0xB3, 0xBB, 0xBA => {
                const m = try self.modrm();
                const bit: u32 = if (op == 0xBA) try self.fetch8() else self.getReg(m.reg, osz);
                const kind: u3 = if (op == 0xBA) m.reg else switch (op) {
                    0xA3 => 4,
                    0xAB => 5,
                    0xB3 => 6,
                    else => 7,
                };
                var addr_rm = m.rm;
                var b = bit;
                if (op != 0xBA) switch (m.rm) {
                    .mem => |a| {
                        const off: i32 = @divFloor(@as(i32, @bitCast(bit)), @as(i32, osz) * 8);
                        addr_rm = .{ .mem = a +% @as(u32, @bitCast(off * @as(i32, osz))) };
                        b = bit & (@as(u32, osz) * 8 - 1);
                    },
                    .reg => {},
                };
                b &= @as(u32, osz) * 8 - 1;
                const v = try self.readRm(addr_rm, osz);
                const one = @as(u32, 1) << @intCast(b);
                self.setFlag(CF, v & one != 0);
                switch (kind) {
                    4 => {},
                    5 => try self.writeRm(addr_rm, osz, v | one),
                    6 => try self.writeRm(addr_rm, osz, v & ~one),
                    7 => try self.writeRm(addr_rm, osz, v ^ one),
                    else => return error.InvalidOpcode,
                }
            },
            0xA4, 0xA5, 0xAC, 0xAD => {
                const m = try self.modrm();
                const count: u32 = (if (op == 0xA4 or op == 0xAC) try self.fetch8() else self.regs[ECX]) & 31;
                if (count == 0) return;
                const dst = try self.readRm(m.rm, osz);
                const src = self.getReg(m.reg, osz);
                const bits: u6 = @intCast(osz * 8);
                var r: u32 = 0;
                if (op <= 0xA5) {
                    const wide = (@as(u64, dst) << bits) | src;
                    r = @truncate(wide >> @intCast(bits - count));
                    self.setFlag(CF, (dst >> @intCast(bits - count)) & 1 != 0);
                } else {
                    const wide = (@as(u64, src) << bits) | dst;
                    r = @truncate(wide >> @intCast(count));
                    self.setFlag(CF, (dst >> @intCast(count - 1)) & 1 != 0);
                }
                r &= maskOf(osz);
                self.setSZP(r, osz);
                try self.writeRm(m.rm, osz, r);
            },
            0xAF => {
                const m = try self.modrm();
                self.setReg(m.reg, osz, self.imul2(signExtend(self.getReg(m.reg, osz), osz), signExtend(try self.readRm(m.rm, osz), osz), osz));
            },
            0xB0, 0xB1 => {
                const sz: u8 = if (op == 0xB0) 1 else osz;
                const m = try self.modrm();
                const v = try self.readRm(m.rm, sz);
                _ = self.alu(7, self.getReg(EAX, sz), v, sz);
                if (self.flag(ZF)) try self.writeRm(m.rm, sz, self.getReg(m.reg, sz)) else self.setReg(EAX, sz, v);
            },
            0xB6, 0xB7, 0xBE, 0xBF => {
                const src_sz: u8 = if (op & 1 == 0) 1 else 2;
                const m = try self.modrm();
                const v = try self.readRm(m.rm, src_sz);
                self.setReg(m.reg, osz, if (op >= 0xBE) signExtend(v, src_sz) else v);
            },
            0xBC, 0xBD => {
                const m = try self.modrm();
                const v = try self.readRm(m.rm, osz);
                self.setFlag(ZF, v == 0);
                if (v != 0) self.setReg(m.reg, osz, if (op == 0xBC) @ctz(v) else 31 - @clz(v));
            },
            0xC0, 0xC1 => {
                const sz: u8 = if (op == 0xC0) 1 else osz;
                const m = try self.modrm();
                const a = try self.readRm(m.rm, sz);
                const r = self.alu(0, a, self.getReg(m.reg, sz), sz);
                self.setReg(m.reg, sz, a);
                try self.writeRm(m.rm, sz, r);
            },
            0xC8...0xCF => {
                const r: u3 = @truncate(op);
                self.regs[r] = @byteSwap(self.regs[r]);
            },
            else => return error.InvalidOpcode,
        }
    }
};

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn testCpu(code: []const u8, buf: []u8) !Cpu {
    @memset(buf, 0);
    @memcpy(buf[0..code.len], code);
    const mem = try testing.allocator.create(Memory);
    mem.* = .{ .base = 0x1000, .bytes = buf };
    var cpu = Cpu.init(mem);
    cpu.eip = 0x1000;
    cpu.regs[ESP] = 0x1000 + @as(u32, @intCast(buf.len));
    // Return into trap 0.
    try cpu.push(trap_base);
    return cpu;
}

test "x86: arithmetic, loops and a call" {
    var buf: [4096]u8 = undefined;
    // sum = 0; for (ecx = 10; ecx; ecx--) sum += ecx; eax = double(sum)
    const code = [_]u8{
        0x31, 0xC0, // xor eax,eax
        0xB9, 0x0A, 0x00, 0x00, 0x00, // mov ecx,10
        0x01, 0xC8, // add eax,ecx
        0xE2, 0xFC, // loop -4
        0x50, // push eax
        0xE8, 0x01, 0x00, 0x00, 0x00, // call +1
        0xC3, // ret (trap 0)
        0x8B, 0x44, 0x24, 0x04, // mov eax,[esp+4]
        0xD1, 0xE0, // shl eax,1
        0xC2, 0x04, 0x00, // ret 4
    };
    var cpu = try testCpu(&code, &buf);
    defer testing.allocator.destroy(cpu.mem);
    const stop = try cpu.run(1000);
    try testing.expectEqual(Stop{ .trap = 0 }, stop);
    try testing.expectEqual(@as(u32, 110), cpu.regs[EAX]);
}

test "x86: flags, signed division, movsx, setcc" {
    var buf: [4096]u8 = undefined;
    const code = [_]u8{
        0xB8, 0xF9, 0xFF, 0xFF, 0xFF, // mov eax,-7
        0x99, // cdq
        0xB9, 0x02, 0x00, 0x00, 0x00, // mov ecx,2
        0xF7, 0xF9, // idiv ecx -> eax=-3, edx=-1
        0x0F, 0xBE, 0xD8, // movsx ebx,al
        0x83, 0xFB, 0xFD, // cmp ebx,-3
        0x0F, 0x94, 0xC1, // sete cl
        0xC3,
    };
    var cpu = try testCpu(&code, &buf);
    defer testing.allocator.destroy(cpu.mem);
    _ = try cpu.run(100);
    try testing.expectEqual(@as(u32, @bitCast(@as(i32, -3))), cpu.regs[EAX]);
    try testing.expectEqual(@as(u32, @bitCast(@as(i32, -1))), cpu.regs[EDX]);
    try testing.expectEqual(@as(u32, 1), cpu.regs[ECX] & 0xff);
}

test "x86: rep movs and repne scas (strlen)" {
    var buf: [4096]u8 = undefined;
    const code = [_]u8{
        0xBE, 0x00, 0x18, 0x00, 0x00, // mov esi,0x1800
        0xBF, 0x00, 0x19, 0x00, 0x00, // mov edi,0x1900
        0xB9, 0x06, 0x00, 0x00, 0x00, // mov ecx,6
        0xFC, // cld
        0xF3, 0xA4, // rep movsb
        0xBF, 0x00, 0x19, 0x00, 0x00, // mov edi,0x1900
        0x83, 0xC9, 0xFF, // or ecx,-1
        0x31, 0xC0, // xor eax,eax
        0xF2, 0xAE, // repne scasb
        0xF7, 0xD1, // not ecx
        0x49, // dec ecx
        0xC3,
    };
    var cpu = try testCpu(&code, &buf);
    defer testing.allocator.destroy(cpu.mem);
    @memcpy(buf[0x800..][0..6], "hello\x00");
    _ = try cpu.run(1000);
    try testing.expectEqualStrings("hello", buf[0x900..][0..5]);
    try testing.expectEqual(@as(u32, 5), cpu.regs[ECX]);
}

test "x87: arithmetic, compare to flags, truncating store" {
    var buf: [4096]u8 = undefined;
    const prog = [_]u8{
        0x89, 0xE5, // mov ebp,esp
        0xD9, 0x05, 0x00, 0x18, 0x00, 0x00, // fld dword [0x1800]   2.5
        0xD8, 0x0D, 0x04, 0x18, 0x00, 0x00, // fmul dword [0x1804]  * 3 = 7.5
        0xD8, 0x1D, 0x08, 0x18, 0x00, 0x00, // fcomp dword [0x1808] vs 10
        0xDF, 0xE0, // fnstsw ax
        0xF6, 0xC4, 0x01, // test ah,1   (C0: less)
        0x0F, 0x95, 0xC3, // setne bl
        0xD9, 0x05, 0x00, 0x18, 0x00, 0x00, // fld 2.5
        0xD9, 0x3D, 0x10, 0x18, 0x00, 0x00, // fnstcw [0x1810]
        0x66, 0xC7, 0x05, 0x12, 0x18, 0x00, 0x00, 0x7F, 0x0F, // mov word [0x1812],0x0f7f
        0xD9, 0x2D, 0x12, 0x18, 0x00, 0x00, // fldcw [0x1812]
        0xDB, 0x1D, 0x14, 0x18, 0x00, 0x00, // fistp dword [0x1814]
        0xC3,
    };
    var cpu = try testCpu(&prog, &buf);
    defer testing.allocator.destroy(cpu.mem);
    std.mem.writeInt(u32, buf[0x800..][0..4], @bitCast(@as(f32, 2.5)), .little);
    std.mem.writeInt(u32, buf[0x804..][0..4], @bitCast(@as(f32, 3)), .little);
    std.mem.writeInt(u32, buf[0x808..][0..4], @bitCast(@as(f32, 10)), .little);
    _ = try cpu.run(1000);
    try testing.expectEqual(@as(u32, 1), cpu.regs[EBX] & 0xff);
    try testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, buf[0x814..][0..4], .little));
}
