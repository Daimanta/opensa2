//! bikref: decode Bink frames with the game's own binkw32.dll, run in the
//! x86 interpreter, as a reference for our decoder. A development tool:
//! the DLL is read from the user's install at run time.
//!
//!   bikref [--data <install>] <file.bik> [--frames N] [--out <dir>]
//!
//! Writes frame_NNN.ppm (24-bit RGB) into the output directory (default
//! "."). The DLL is told the CPU has no MMX (CPUID reports nothing), so it
//! takes its plain x86 code paths. Windows, sound and thread calls are
//! stubbed; file reads go to the host.

const std = @import("std");
const armada = @import("armada");
const emu = armada.script.emu;
const Machine = emu.Machine;
const Error = emu.Error;

const Host = struct {
    gpa: std.mem.Allocator,
    /// The one file BinkOpen may open, whatever name it asks for.
    file: []const u8,
    pos: usize = 0,
    ticks: u32 = 0,
};
var host: Host = undefined;

fn ok(m: *Machine, v: u32, args: u32) u32 {
    m.cpu.regs[armada.script.x86.EAX] = v;
    return args * 4;
}

/// A stub returning 0 that pops `@intFromPtr(ctx) - 1` arguments.
fn stub(m: *Machine, ctx: ?*anyopaque) Error!u32 {
    return ok(m, 0, @intCast(@intFromPtr(ctx) - 1));
}

const Stub = struct { name: []const u8, args: u32, result: u32 = 0 };

fn stubWith(comptime result: u32) emu.Handler {
    return struct {
        fn f(m: *Machine, ctx: ?*anyopaque) Error!u32 {
            return ok(m, result, @intCast(@intFromPtr(ctx) - 1));
        }
    }.f;
}

const user32 = [_]Stub{
    .{ .name = "MessageBoxA", .args = 4 },            .{ .name = "ClientToScreen", .args = 2 },
    .{ .name = "GetCursorPos", .args = 1 },           .{ .name = "ReleaseDC", .args = 2 },
    .{ .name = "GetDC", .args = 1 },                  .{ .name = "GetSystemMetrics", .args = 1 },
    .{ .name = "EndPaint", .args = 2 },               .{ .name = "BeginPaint", .args = 2 },
    .{ .name = "DefWindowProcA", .args = 4 },         .{ .name = "UnregisterClassA", .args = 2 },
    .{ .name = "DestroyWindow", .args = 1 },          .{ .name = "SetCursor", .args = 1 },
    .{ .name = "ShowCursor", .args = 1 },             .{ .name = "ScreenToClient", .args = 2 },
    .{ .name = "PeekMessageA", .args = 5 },           .{ .name = "CreateWindowExA", .args = 12 },
    .{ .name = "GetTopWindow", .args = 1 },           .{ .name = "GetWindow", .args = 2 },
    .{ .name = "GetWindowLongA", .args = 2 },         .{ .name = "GetWindowThreadProcessId", .args = 2 },
    .{ .name = "GetActiveWindow", .args = 0 },        .{ .name = "GetClassLongA", .args = 2 },
    .{ .name = "ChangeDisplaySettingsA", .args = 2 }, .{ .name = "GetWindowRect", .args = 2 },
    .{ .name = "GetClientRect", .args = 2 },          .{ .name = "IsWindowVisible", .args = 1 },
    .{ .name = "RegisterClassA", .args = 1 },
};
const gdi32 = [_]Stub{
    .{ .name = "GetDIBits", .args = 7 },              .{ .name = "SetStretchBltMode", .args = 2 },
    .{ .name = "StretchBlt", .args = 11 },            .{ .name = "CreateCompatibleDC", .args = 1 },
    .{ .name = "CreateCompatibleBitmap", .args = 3 }, .{ .name = "GetDeviceCaps", .args = 2 },
    .{ .name = "DeleteObject", .args = 1 },           .{ .name = "CreateDIBSection", .args = 6 },
    .{ .name = "DeleteDC", .args = 1 },               .{ .name = "SelectObject", .args = 2 },
    .{ .name = "GetPixel", .args = 3 },               .{ .name = "SetPixel", .args = 4 },
};
const winmm = [_]Stub{
    .{ .name = "waveOutUnprepareHeader", .args = 3 }, .{ .name = "waveOutPause", .args = 1 },
    .{ .name = "waveOutRestart", .args = 1 },         .{ .name = "waveOutReset", .args = 1 },
    .{ .name = "waveOutClose", .args = 1 },           .{ .name = "waveOutSetVolume", .args = 2 },
    .{ .name = "waveOutWrite", .args = 3 },           .{ .name = "waveOutOpen", .args = 6 },
    .{ .name = "waveOutPrepareHeader", .args = 3 },
};
/// KERNEL32 exports the interpreter has no stand-in for.
const kernel32_stubs = [_]Stub{
    .{ .name = "ResumeThread", .args = 1 },                     .{ .name = "SetEvent", .args = 1, .result = 1 },
    .{ .name = "CreateMutexA", .args = 3, .result = 0x88 },     .{ .name = "CreateThread", .args = 6, .result = 0x8a },
    .{ .name = "FreeLibrary", .args = 1, .result = 1 },         .{ .name = "SetErrorMode", .args = 1 },
    .{ .name = "GetCurrentProcessId", .args = 0, .result = 1 }, .{ .name = "CreateEventA", .args = 4, .result = 0x89 },
    .{ .name = "WaitForMultipleObjects", .args = 4 },           .{ .name = "ReleaseMutex", .args = 1, .result = 1 },
    .{ .name = "WaitForSingleObject", .args = 2 },
};

fn addStubs(m: *Machine, comptime list: []const Stub) !void {
    inline for (list) |s| _ = try m.addTrap(s.name, stubWith(s.result), @ptrFromInt(s.args + 1));
}

// ------------------------------------------------------------ file I/O

const file_handle: u32 = 0x77;

fn CreateFileA(m: *Machine, _: ?*anyopaque) Error!u32 {
    const name = try m.mem.cstr(try m.arg(0));
    std.debug.print("  CreateFileA({s})\n", .{name});
    host.pos = 0;
    return ok(m, file_handle, 7);
}
fn ReadFile(m: *Machine, _: ?*anyopaque) Error!u32 {
    // (handle, buffer, count, *read, overlapped)
    const want = try m.arg(2);
    const n: u32 = @intCast(@min(want, host.file.len -| host.pos));
    const dst = try m.mem.slice(try m.arg(1), n);
    @memcpy(dst, host.file[host.pos..][0..n]);
    host.pos += n;
    const read_ptr = try m.arg(3);
    if (read_ptr != 0) std.mem.writeInt(u32, (try m.mem.slice(read_ptr, 4))[0..4], n, .little);
    return ok(m, 1, 5);
}
fn SetFilePointer(m: *Machine, _: ?*anyopaque) Error!u32 {
    // (handle, distance, *high, method)
    const dist: i32 = @bitCast(try m.arg(1));
    const base: i64 = switch (try m.arg(3)) {
        0 => 0,
        1 => @intCast(host.pos),
        else => @intCast(host.file.len),
    };
    host.pos = @intCast(std.math.clamp(base + dist, 0, @as(i64, @intCast(host.file.len))));
    return ok(m, @intCast(host.pos), 4);
}
fn CloseHandle(m: *Machine, _: ?*anyopaque) Error!u32 {
    return ok(m, 1, 1);
}
fn GetDirectory(m: *Machine, _: ?*anyopaque) Error!u32 {
    // (buffer, size): "C:\"
    if (try m.arg(1) >= 4) @memcpy(try m.mem.slice(try m.arg(0), 4), "C:\\\x00");
    return ok(m, 3, 2);
}
fn QueryPerformanceCounter(m: *Machine, _: ?*anyopaque) Error!u32 {
    host.ticks +%= 1000;
    std.mem.writeInt(u64, (try m.mem.slice(try m.arg(0), 8))[0..8], host.ticks, .little);
    return ok(m, 1, 1);
}
fn QueryPerformanceFrequency(m: *Machine, _: ?*anyopaque) Error!u32 {
    std.mem.writeInt(u64, (try m.mem.slice(try m.arg(0), 8))[0..8], 1_000_000, .little);
    return ok(m, 1, 1);
}
fn timeGetTime(m: *Machine, _: ?*anyopaque) Error!u32 {
    host.ticks +%= 1;
    return ok(m, host.ticks, 0);
}

const Others = struct {
    m: *Machine,
    fn resolve(ptr: *anyopaque, dll: []const u8, fname: ?[]const u8, _: u16) ?u32 {
        const self: *Others = @ptrCast(@alignCast(ptr));
        const name = fname orelse return null;
        if (std.ascii.eqlIgnoreCase(dll, "winmm.dll") and std.mem.eql(u8, name, "timeGetTime"))
            return self.m.addTrap("timeGetTime", timeGetTime, null) catch null;
        const lists = .{ .{ "user32.dll", &user32 }, .{ "gdi32.dll", &gdi32 }, .{ "winmm.dll", &winmm } };
        inline for (lists) |l| if (std.ascii.eqlIgnoreCase(dll, l[0])) {
            for (l[1]) |s| if (std.mem.eql(u8, s.name, name))
                return self.m.addTrap(s.name, stub, @ptrFromInt(s.args + 1)) catch null;
        };
        std.debug.print("bikref: no stand-in for {s}!{s}\n", .{ dll, name });
        return null;
    }
};

/// A guest call that reports where the guest stopped if it faults.
fn call(m: *Machine, addr: u32, args: []const u32, this: ?u32) !u32 {
    return m.call(addr, args, this) catch |err| {
        const r = m.cpu.regs;
        std.debug.print("guest fault {t} at eip 0x{x} (eax {x} ebx {x} ecx {x} edx {x} esi {x} edi {x} esp {x})\n", .{ err, m.cpu.eip, r[0], r[3], r[1], r[2], r[6], r[7], r[4] });
        return err;
    };
}

const Counts = struct {
    gpa: std.mem.Allocator,
    base: u32,
    map: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    fn hit(ctx: *anyopaque, target: u32) void {
        const self: *Counts = @ptrCast(@alignCast(ctx));
        const gop = self.map.getOrPut(self.gpa, target) catch return;
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
    }
    fn print(self: *Counts) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            const a = e.key_ptr.*;
            const shown = if (a >= self.base and a < self.base + 0x100000) a - self.base + 0x3000_0000 else a;
            std.debug.print("call 0x{x:0>8} {d}\n", .{ shown, e.value_ptr.* });
        }
    }
};

/// Records the DLL's plane decoder calls (0x30009870): destination,
/// width, height, stride, so its planes can be read back.
const Planes = struct {
    m: *Machine,
    target: u32,
    seen: [4][4]u32 = undefined,
    data: [4]u32 = undefined,
    n: usize = 0,
    /// --types: the DLL's block-type bundle after each refill.
    types: bool = false,
    type_bundle: u32 = 0,
    row: u32 = 0,
    fn hit(ctx: *anyopaque, target: u32) void {
        const self: *Planes = @ptrCast(@alignCast(ctx));
        if (self.types) {
            const esp = self.m.cpu.regs[armada.script.x86.ESP];
            const arg0 = std.mem.readInt(u32, (self.m.mem.slice(esp + 4, 4) catch return)[0..4], .little);
            const base = self.target - 0x9870;
            if (target == base + 0xb640) {
                if (self.type_bundle == 0 or self.row & 1 == 0) self.type_bundle = arg0;
                self.row +%= 1;
            } else if (target == base + 0xbb80 and self.type_bundle != 0) {
                const bd = self.m.mem.slice(self.type_bundle, 0x30) catch return;
                const cur = std.mem.readInt(u32, bd[0..4], .little);
                const end = std.mem.readInt(u32, bd[4..8], .little);
                const buf = std.mem.readInt(u32, bd[0x2c..][0..4], .little);
                std.debug.print("DLL types plane {d} row {d}: cur +{d} end +{d}:", .{ self.n -| 1, self.row / 2 - 1, cur -% buf, end -% buf });
                if (end > cur and end - cur < 200) for (self.m.mem.slice(cur, end - cur) catch return) |v| std.debug.print(" {d}", .{v});
                std.debug.print("\n", .{});
            }
        }
        if (target != self.target or self.n >= 4) return;
        self.row = 0;
        self.type_bundle = 0;
        const esp = self.m.cpu.regs[armada.script.x86.ESP];
        const args = self.m.mem.slice(esp + 4, 24) catch return;
        const a = struct {
            fn at(x: []const u8, k: usize) u32 {
                return std.mem.readInt(u32, x[k * 4 ..][0..4], .little);
            }
        }.at;
        self.seen[self.n] = .{ a(args, 0), a(args, 2), a(args, 3), a(args, 4) };
        self.data[self.n] = a(args, 5);
        self.n += 1;
    }
};

/// --audio: captures each audio block the DLL decodes (0x30014230): at
/// every entry the previous block's samples are still in the decoder's
/// output buffer ([s + 0x10]; frame length [s], overlap [s + 8]).
const AudioCapture = struct {
    m: *Machine,
    target: u32,
    gpa: std.mem.Allocator,
    state: u32 = 0,
    blocks: std.ArrayList([]i16) = .empty,
    fn hit(ctx: *anyopaque, target: u32) void {
        const self: *AudioCapture = @ptrCast(@alignCast(ctx));
        if (target != self.target) return;
        self.flush();
        const esp = self.m.cpu.regs[armada.script.x86.ESP];
        self.state = std.mem.readInt(u32, (self.m.mem.slice(esp + 4, 4) catch return)[0..4], .little);
    }
    /// Takes the block now in the output buffer (if one was decoded).
    fn flush(self: *AudioCapture) void {
        if (self.state == 0) return;
        const st = self.m.mem.slice(self.state, 0x14) catch return;
        const len = std.mem.readInt(u32, st[0..4], .little);
        const overlap = std.mem.readInt(u32, st[8..12], .little);
        const buf = std.mem.readInt(u32, st[0x10..][0..4], .little);
        const raw = self.m.mem.slice(buf, (len - overlap) * 2) catch return;
        const samples = self.gpa.alloc(i16, len - overlap) catch return;
        for (samples, 0..) |*v, k| v.* = std.mem.readInt(i16, raw[k * 2 ..][0..2], .little);
        self.blocks.append(self.gpa, samples) catch {};
        self.state = 0;
    }
};

/// Our planes against the DLL's, pixel for pixel.
fn comparePlanes(d: *const armada.bink_video.Decoder, m: *Machine, pl: *const Planes, f: usize) void {
    if (pl.n >= 3) std.debug.print("DLL plane data: luma +{d}, chroma 1 +{d}, chroma 2 +{d} (from luma start)\n", .{ 0, pl.data[1] - pl.data[0], pl.data[2] - pl.data[0] });
    for (0..pl.n) |i| {
        const s = pl.seen[i];
        const ours = d.plane(i);
        var bad: usize = 0;
        var first: ?[2]u32 = null;
        for (0..s[2]) |y| for (0..s[1]) |x| {
            const theirs = (m.mem.slice(s[0] + @as(u32, @intCast(y)) * s[3] + @as(u32, @intCast(x)), 1) catch return)[0];
            if (theirs != ours.pixels[y * ours.stride + x]) {
                bad += 1;
                if (first == null) first = .{ @intCast(x), @intCast(y) };
            }
        };
        if (first) |fb| {
            std.debug.print("frame {d} plane {d} ({d}x{d}): {d} pixels differ, first at block ({d},{d})\n", .{ f, i, s[1], s[2], bad, fb[0] / 8, fb[1] / 8 });
            // The first differing row of that block: theirs / ours.
            const bx = fb[0] / 8 * 8;
            for (0..8) |k| {
                const x: u32 = bx + @as(u32, @intCast(k));
                const t = (m.mem.slice(s[0] + fb[1] * s[3] + x, 1) catch return)[0];
                std.debug.print("  {d}/{d}", .{ t, ours.pixels[fb[1] * ours.stride + x] });
            }
            std.debug.print("\n", .{});
        } else std.debug.print("frame {d} plane {d} ({d}x{d}): identical\n", .{ f, i, s[1], s[2] });
    }
}

/// BT.601 (studio range) of our planes against the DLL's 32-bit output,
/// with the chroma planes taken both ways round.
fn compareFrame(d: *const armada.bink_video.Decoder, px: []const u8, w: u32, h: u32, f: usize) void {
    const yp = d.plane(0);
    const c1 = d.plane(1);
    const c2 = d.plane(2);
    var best: [2]f64 = .{ 0, 0 };
    var worst: [2]u32 = .{ 0, 0 };
    for (0..2) |swap| {
        var sq: f64 = 0;
        var mx: u32 = 0;
        for (0..h) |yy| for (0..w) |xx| {
            const Y: f64 = @floatFromInt(yp.pixels[yy * yp.stride + xx]);
            const a: f64 = @floatFromInt(c1.pixels[(yy / 2) * c1.stride + xx / 2]);
            const b: f64 = @floatFromInt(c2.pixels[(yy / 2) * c2.stride + xx / 2]);
            const U = (if (swap == 0) a else b) - 128;
            const V = (if (swap == 0) b else a) - 128;
            const yy2 = 1.164 * (Y - 16);
            const rgb = [3]f64{ yy2 + 1.596 * V, yy2 - 0.813 * V - 0.391 * U, yy2 + 2.018 * U };
            const o = (yy * w + xx) * 4;
            const ref = [3]u8{ px[o + 2], px[o + 1], px[o] };
            for (0..3) |k| {
                const v: f64 = std.math.clamp(@round(rgb[k]), 0, 255);
                const diff: u32 = @intFromFloat(@abs(v - @as(f64, @floatFromInt(ref[k]))));
                sq += @as(f64, @floatFromInt(diff * diff));
                mx = @max(mx, diff);
            }
        };
        const mse = sq / @as(f64, @floatFromInt(w * h * 3));
        best[swap] = if (mse == 0) 99 else 10 * std.math.log10(255.0 * 255.0 / mse);
        worst[swap] = mx;
    }
    std.debug.print("frame {d}: PSNR {d:.1} dB (max {d}) / chroma swapped {d:.1} dB (max {d})\n", .{ f, best[0], worst[0], best[1], worst[1] });
}

/// Our audio decoder over the same packets, block by block, against the
/// DLL's blocks.
fn compareAudio(arena: std.mem.Allocator, dll: []const u8, file: []const u8, cap: *AudioCapture) !void {
    cap.flush();
    const t = try armada.bink_tables.load(arena, dll);
    const b = try armada.bink.parse(arena, file);
    if (b.audio.len == 0) return;
    const tr = b.audio[0];
    const channels: u32 = if (tr.flags & 0x2000 != 0) 2 else 1;
    var d = try armada.bink_audio.Decoder.init(arena, &t.audio, tr.sample_rate, channels);
    var n: usize = 0;
    var max: u32 = 0;
    var sum: u64 = 0;
    var count: u64 = 0;
    var off_by: [3]u64 = @splat(0);
    frames: for (0..b.frames) |f| {
        const p = try b.packet(@intCast(f));
        if (p.len < 4) continue;
        const size = std.mem.readInt(u32, p[0..4], .little);
        if (size < 4) continue;
        const data = p[4..][0..size];
        var left = std.mem.readInt(u32, data[0..4], .little) / 2;
        var at: usize = 4;
        while (left > 0 and at < data.len) {
            if (n >= cap.blocks.items.len) break :frames;
            at += d.block(data[at..]);
            const theirs = cap.blocks.items[n];
            for (theirs, d.out[0..theirs.len]) |x, y| {
                const diff: u32 = @abs(@as(i32, x) - y);
                max = @max(max, diff);
                sum += diff;
                count += 1;
                off_by[@min(diff, 2)] += 1;
            }
            if (n < 3 or diff_block(theirs, d.out[0..theirs.len]) > 2) {
                if (n < 3) std.debug.print("block {d}: theirs {any}\n          ours   {any}\n", .{ n, theirs[0..8], d.out[0..8] });
            }
            n += 1;
            left -|= @intCast(theirs.len);
        }
    }
    std.debug.print("audio: {d} blocks compared (DLL decoded {d}); max diff {d}, mean {d:.3}; exact {d}, ±1 {d}, more {d}\n", .{ n, cap.blocks.items.len, max, @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(@max(count, 1))), off_by[0], off_by[1], off_by[2] });
}

fn diff_block(a: []const i16, b: []const i16) u32 {
    var m: u32 = 0;
    for (a, b) |x, y| m = @max(m, @abs(@as(i32, x) - y));
    return m;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var data: ?[]const u8 = null;
    var path: ?[]const u8 = null;
    var frames: u32 = 1;
    var count_calls = false;
    var compare = false;
    var types = false;
    var ours_only = false;
    var audio = false;
    var out: []const u8 = ".";
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--data") and i + 1 < args.len) {
            i += 1;
            data = args[i];
        } else if (std.mem.eql(u8, args[i], "--frames") and i + 1 < args.len) {
            i += 1;
            frames = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--trace") and i + 1 < args.len) {
            i += 1;
            armada.bink_video.trace_rows = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--audio")) {
            audio = true;
        } else if (std.mem.eql(u8, args[i], "--ours")) {
            ours_only = true;
        } else if (std.mem.eql(u8, args[i], "--types")) {
            types = true;
        } else if (std.mem.eql(u8, args[i], "--compare")) {
            compare = true;
        } else if (std.mem.eql(u8, args[i], "--calls")) {
            count_calls = true;
        } else if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            out = args[i];
        } else path = args[i];
    }
    const bik_path = path orelse {
        std.debug.print("usage: bikref [--data <install>] <file.bik> [--frames N] [--out <dir>]\n", .{});
        return;
    };
    var install = try armada.install.open(io, data, init.environ_map);
    defer install.close(io);
    const dll = try install.dir.readFileAlloc(io, "binkw32.dll", arena, .limited(4 << 20));
    host = .{ .gpa = arena, .file = try install.dir.readFileAlloc(io, bik_path, arena, .limited(256 << 20)) };

    // --ours: our decoder alone over the whole file (no DLL).
    if (ours_only) {
        const t = try armada.bink_tables.load(arena, dll);
        const b = try armada.bink.parse(arena, host.file);
        var d = try armada.bink_video.Decoder.init(arena, &t, b);
        var errors: u32 = 0;
        for (0..b.frames) |f| d.decode(try b.video(@intCast(f))) catch |err| {
            errors += 1;
            std.debug.print("frame {d}: {t}\n", .{ f, err });
        };
        std.debug.print("ours: {d} frames, {d} errors\n", .{ b.frames, errors });
        if (b.audio.len > 0) {
            const tr = b.audio[0];
            const ch: u32 = if (tr.flags & 0x2000 != 0) 2 else 1;
            var ad = try armada.bink_audio.Decoder.init(arena, &t.audio, tr.sample_rate, ch);
            var pcm: std.ArrayList(i16) = .empty;
            for (0..b.frames) |f| {
                const p = try b.packet(@intCast(f));
                const size = std.mem.readInt(u32, p[0..4], .little);
                if (size >= 4) try ad.decodePacket(p[4..][0..size], &pcm);
            }
            var peak: i32 = 0;
            for (pcm.items) |v| peak = @max(peak, @as(i32, @intCast(@abs(@as(i32, v)))));
            const secs = @as(f64, @floatFromInt(pcm.items.len / ch)) / @as(f64, @floatFromInt(tr.sample_rate));
            std.debug.print("audio: {d} Hz × {d}: {d:.2} s (video {d:.2} s), peak {d}\n", .{ tr.sample_rate, ch, secs, @as(f64, @floatFromInt(b.frames)) / b.fps(), peak });
        }
        return;
    }

    // Our own reading of the container, for comparison.
    if (armada.bink.parse(arena, host.file)) |b| {
        var keys: u32 = 0;
        var largest: usize = 0;
        for (0..b.frames) |f| {
            keys += @intFromBool(b.isKeyframe(@intCast(f)));
            largest = @max(largest, (try b.video(@intCast(f))).len);
        }
        std.debug.print("parsed: BIK{c} {d}x{d} {d} frames at {d:.2} fps, {d} keyframes, {d} audio tracks, largest video packet {d} (header says {d}), index ends at {d} of {d} bytes\n", .{ b.revision, b.width, b.height, b.frames, b.fps(), keys, b.audio.len, largest, b.largest_frame, b.index[b.frames] & ~@as(u32, 1), host.file.len });
    } else |err| std.debug.print("parse: {t}\n", .{err});

    const m = try Machine.init(std.heap.page_allocator, emu.default_size);
    defer m.deinit();
    try addStubs(m, &kernel32_stubs);
    _ = try m.addTrap("CreateFileA", CreateFileA, null);
    _ = try m.addTrap("ReadFile", ReadFile, null);
    _ = try m.addTrap("SetFilePointer", SetFilePointer, null);
    _ = try m.addTrap("CloseHandle", CloseHandle, null);
    _ = try m.addTrap("GetSystemDirectoryA", GetDirectory, null);
    _ = try m.addTrap("GetWindowsDirectoryA", GetDirectory, null);
    _ = try m.addTrap("QueryPerformanceCounter", QueryPerformanceCounter, null);
    _ = try m.addTrap("QueryPerformanceFrequency", QueryPerformanceFrequency, null);
    var others: Others = .{ .m = m };
    const img = try m.loadImage(arena, "binkw32", dll, .{ .context = &others, .resolve = Others.resolve });
    if (try call(m, img.image.entryAddress().?, &.{ img.image.base, 1, 0 }, null) == 0) return error.DllInitFailed;
    const open = img.image.exportAddress("_BinkOpen@8") orelse return error.NoBinkOpen;
    const do_frame = img.image.exportAddress("_BinkDoFrame@4").?;
    const copy = img.image.exportAddress("_BinkCopyToBuffer@28").?;
    const next = img.image.exportAddress("_BinkNextFrame@4").?;

    // --audio: give Bink a sound system (WaveOut) so it decodes audio.
    if (audio) {
        const set = img.image.exportAddress("_BinkSetSoundSystem@8") orelse return error.NoSoundSystem;
        const wave = img.image.exportAddress("_BinkOpenWaveOut@4") orelse return error.NoWaveOut;
        std.debug.print("BinkSetSoundSystem -> {d}\n", .{try call(m, set, &.{ wave, 0 }, null)});
    }

    const name_addr = try m.alloc(16, 4);
    @memcpy(try m.mem.slice(name_addr, 10), "video.bik\x00");
    // 0x08000000: no threaded I/O (BinkOpen skips its I/O thread; the
    // interpreter runs no threads).
    const bink = try call(m, open, &.{ name_addr, 0x0800_0000 }, null);
    if (bink == 0) {
        std.debug.print("BinkOpen failed\n", .{});
        return;
    }
    const head = try m.mem.slice(bink, 16);
    const w = std.mem.readInt(u32, head[0..4], .little);
    const h = std.mem.readInt(u32, head[4..8], .little);
    const total = std.mem.readInt(u32, head[8..12], .little);
    std.debug.print("{s}: {d}x{d}, {d} frames\n", .{ bik_path, w, h, total });

    // --calls: which DLL functions run while decoding (addresses as in
    // the DLL's own disassembly, base 0x30000000).
    var counts: Counts = .{ .gpa = arena, .base = img.image.base };
    if (count_calls) m.cpu.on_call = .{ .ctx = &counts, .f = Counts.hit };
    var planes: Planes = .{ .m = m, .target = img.image.base + 0x9870, .types = types };
    if (compare) m.cpu.on_call = .{ .ctx = &planes, .f = Planes.hit };
    var capture: AudioCapture = .{ .m = m, .target = img.image.base + 0x14230, .gpa = arena };
    if (audio and !compare) m.cpu.on_call = .{ .ctx = &capture, .f = AudioCapture.hit };
    const steps0 = m.cpu.steps;

    // --compare: our decoder next to the DLL.
    var ours: ?armada.bink_video.Decoder = null;
    var parsed: ?armada.bink.Bink = null;
    var tables: armada.bink_tables.Tables = undefined;
    if (compare) {
        // From a scratch copy that is then spoiled: the tables must not
        // point into the DLL's bytes (opensa2 frees them after loading).
        const scratch = try arena.dupe(u8, dll);
        tables = try armada.bink_tables.load(arena, scratch);
        @memset(scratch, 0xcc);
        parsed = try armada.bink.parse(arena, host.file);
        ours = try armada.bink_video.Decoder.init(arena, &tables, parsed.?);
    }

    const pitch = w * 4;
    const buf = try m.alloc(pitch * h, 16);
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, out, .{});
    defer dir.close(io);
    const rgb = try arena.alloc(u8, w * h * 3);
    for (0..@min(frames, total)) |f| {
        planes.n = 0;
        _ = try call(m, do_frame, &.{bink}, null);
        // Surface type 3: 32-bit BGRx.
        _ = try call(m, copy, &.{ bink, buf, pitch, h, 0, 0, 3 }, null);
        const px = try m.mem.slice(buf, pitch * h);
        if (ours) |*d| {
            d.decode(try parsed.?.video(@intCast(f))) catch |err| std.debug.print("frame {d}: our decoder: {t}\n", .{ f, err });
            comparePlanes(d, m, &planes, f);
            compareFrame(d, px, w, h, f);
        }
        for (0..w * h) |p| {
            rgb[p * 3 + 0] = px[p * 4 + 2];
            rgb[p * 3 + 1] = px[p * 4 + 1];
            rgb[p * 3 + 2] = px[p * 4 + 0];
        }
        var name_buf: [32]u8 = undefined;
        const fname = try std.fmt.bufPrint(&name_buf, "frame_{d:0>3}.ppm", .{f});
        var header_buf: [32]u8 = undefined;
        const header = try std.fmt.bufPrint(&header_buf, "P6\n{d} {d}\n255\n", .{ w, h });
        const all = try arena.alloc(u8, header.len + rgb.len);
        @memcpy(all[0..header.len], header);
        @memcpy(all[header.len..], rgb);
        try dir.writeFile(io, .{ .sub_path = fname, .data = all });
        if (f + 1 < total) _ = try call(m, next, &.{bink}, null);
    }
    std.debug.print("wrote {d} frames to {s} ({d} guest instructions)\n", .{ @min(frames, total), out, m.cpu.steps - steps0 });
    if (audio and !compare) try compareAudio(arena, dll, host.file, &capture);
    if (count_calls) counts.print();
}
