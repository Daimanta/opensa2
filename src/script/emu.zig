//! A machine for the mission DLLs on any host: the x86 interpreter
//! (`x86.zig`), one flat block of guest memory, and stand-ins for the
//! KERNEL32 functions the DLLs' statically linked C runtime imports.
//!
//! Guest memory layout:
//!   0x0001_0000  thread block (FS), process data, strings
//!   0x0010_0000  stack (grows down from 0x0030_0000)
//!   0x0040_0000  DLL images, one after another
//!   images end   heap (HeapAlloc, VirtualAlloc, host allocations) to the end
//!
//! Host functions (KERNEL32, and whatever the embedder registers, such as
//! the game's script interface) are traps: `addTrap` returns a guest
//! address that, when called, runs the handler. Handlers read their
//! arguments with `arg`, set EAX (or push ST0) and return how many
//! argument bytes the callee pops.

const std = @import("std");
const Allocator = std.mem.Allocator;
const x86 = @import("x86.zig");
const loader = @import("loader.zig");

pub const Error = error{ OutOfGuestMemory, GuestExited, GuestFault, GuestRanAway, TooManyTraps } || x86.Fault || Allocator.Error;

pub const memory_base: u32 = 0x0001_0000;
const tib_addr: u32 = 0x0001_0000;
const strings_addr: u32 = 0x0001_2000;
const stack_low: u32 = 0x0010_0000;
const stack_top: u32 = 0x0030_0000;
const images_addr: u32 = 0x0040_0000;
/// Guest memory size (from memory_base).
pub const default_size: u32 = 128 * 1024 * 1024;

/// Trap 0: a guest function called from the host returned.
const return_trap: u32 = 0;

pub const Handler = *const fn (m: *Machine, ctx: ?*anyopaque) Error!u32;

const Trap = struct {
    name: []const u8,
    handler: Handler,
    ctx: ?*anyopaque = null,
};

const Block = struct { addr: u32, size: u32 };

pub const Machine = struct {
    gpa: Allocator,
    mem: x86.Memory,
    cpu: x86.Cpu,
    traps: std.ArrayList(Trap) = .empty,
    /// Free heap ranges, by address.
    free: std.ArrayList(Block) = .empty,
    /// Live allocations: address -> size.
    used: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    next_image: u32 = images_addr,
    heap_start: u32 = 0,
    tls: [64]u32 = @splat(0),
    tls_used: u64 = 0,
    last_error: u32 = 0,
    /// Text the guest wrote (OutputDebugString, WriteFile).
    log: std.ArrayList(u8) = .empty,
    /// Names of KERNEL32 functions asked for that have no stand-in.
    missing: std.ArrayList([]const u8) = .empty,
    images: std.ArrayList(Loaded) = .empty,
    /// Instructions a single host->guest call may run.
    call_budget: u64 = 2_000_000_000,

    pub const Loaded = struct { name: []const u8, image: loader.Image };

    pub fn init(gpa: Allocator, size: u32) Error!*Machine {
        const self = try gpa.create(Machine);
        errdefer gpa.destroy(self);
        const bytes = try gpa.alignedAlloc(u8, .@"16", size);
        @memset(bytes, 0);
        self.* = .{ .gpa = gpa, .mem = .{ .base = memory_base, .bytes = bytes }, .cpu = undefined };
        self.cpu = x86.Cpu.init(&self.mem);
        self.cpu.fs_base = tib_addr;
        self.cpu.regs[x86.ESP] = stack_top;
        // Thread block: SEH chain end, stack limits, self pointer.
        try self.mem.write(u32, tib_addr + 0x00, 0xffff_ffff);
        try self.mem.write(u32, tib_addr + 0x04, stack_top);
        try self.mem.write(u32, tib_addr + 0x08, stack_low);
        try self.mem.write(u32, tib_addr + 0x18, tib_addr);
        try self.mem.write(u32, tib_addr + 0x20, 1); // process id
        try self.mem.write(u32, tib_addr + 0x24, 1); // thread id
        // Strings the runtime asks for.
        try self.putString(strings_addr, "Armada2.exe");
        try self.putString(strings_addr + 0x40, "C:\\Armada2\\Armada2.exe");
        // Empty environment blocks (two NULs; wide: four).
        try self.mem.write(u32, strings_addr + 0x80, 0);
        try self.mem.write(u32, strings_addr + 0x84, 0);
        try self.registerKernel32();
        return self;
    }

    pub fn deinit(self: *Machine) void {
        const gpa = self.gpa;
        gpa.free(@as([]align(16) u8, @alignCast(self.mem.bytes)));
        self.traps.deinit(gpa);
        self.free.deinit(gpa);
        self.used.deinit(gpa);
        self.log.deinit(gpa);
        self.missing.deinit(gpa);
        self.images.deinit(gpa);
        gpa.destroy(self);
    }

    fn putString(self: *Machine, addr: u32, s: []const u8) Error!void {
        const dst = try self.mem.slice(addr, @intCast(s.len + 1));
        @memcpy(dst[0..s.len], s);
        dst[s.len] = 0;
    }

    // ------------------------------------------------------------ traps

    /// A guest address that runs `handler` when called.
    pub fn addTrap(self: *Machine, name: []const u8, handler: Handler, ctx: ?*anyopaque) Error!u32 {
        if (self.traps.items.len >= 0xffff) return error.TooManyTraps;
        if (self.traps.items.len == 0) try self.traps.append(self.gpa, .{ .name = "<return>", .handler = undefined });
        try self.traps.append(self.gpa, .{ .name = name, .handler = handler, .ctx = ctx });
        return x86.trap_base + @as(u32, @intCast(self.traps.items.len - 1));
    }

    /// Argument `n` of the host function being run (32-bit slots).
    pub fn arg(self: *const Machine, n: u32) Error!u32 {
        return self.cpu.arg(n);
    }

    /// Runs the guest until the current host->guest call returns,
    /// handling traps on the way.
    fn runToReturn(self: *Machine) Error!void {
        var left = self.call_budget;
        while (true) {
            const before = self.cpu.steps;
            const stop = try self.cpu.run(left);
            const used = self.cpu.steps - before;
            if (used >= left) return error.GuestRanAway;
            left -= used;
            switch (stop) {
                .budget => return error.GuestRanAway,
                .trap => |n| {
                    if (n == return_trap) return;
                    if (n >= self.traps.items.len) return error.GuestFault;
                    const t = self.traps.items[n];
                    const pop_bytes = try t.handler(self, t.ctx);
                    try self.cpu.ret(pop_bytes);
                },
            }
        }
    }

    /// Calls guest function `addr` with `args` (cdecl/stdcall alike: the
    /// stack pointer is restored afterwards) and returns EAX. `this` goes
    /// in ECX for thiscall methods.
    pub fn call(self: *Machine, addr: u32, args: []const u32, this: ?u32) Error!u32 {
        const saved_esp = self.cpu.regs[x86.ESP];
        const saved_eip = self.cpu.eip;
        const saved = self.cpu.regs;
        if (this) |t| self.cpu.regs[x86.ECX] = t;
        try self.cpu.call(addr, args, return_trap);
        try self.runToReturn();
        const result = self.cpu.regs[x86.EAX];
        // Callee-saved registers as the caller left them (nested calls).
        self.cpu.regs = saved;
        self.cpu.regs[x86.EAX] = result;
        self.cpu.regs[x86.ESP] = saved_esp;
        self.cpu.eip = saved_eip;
        return result;
    }

    /// As `call`, for functions returning a float (in ST0).
    pub fn callFloat(self: *Machine, addr: u32, args: []const u32, this: ?u32) Error!f32 {
        _ = try self.call(addr, args, this);
        return @floatCast(self.cpu.fpop());
    }

    // ------------------------------------------------------------ heap

    fn initHeap(self: *Machine) Error!void {
        if (self.heap_start != 0) return;
        self.heap_start = std.mem.alignForward(u32, self.next_image, 0x10000);
        const end = memory_base + @as(u32, @intCast(self.mem.bytes.len));
        try self.free.append(self.gpa, .{ .addr = self.heap_start, .size = end - self.heap_start });
    }

    /// Allocates `size` bytes of guest memory (zeroed).
    pub fn alloc(self: *Machine, size_in: u32, alignment: u32) Error!u32 {
        try self.initHeap();
        const size = std.mem.alignForward(u32, @max(size_in, 1), 16);
        for (self.free.items, 0..) |*b, i| {
            const start = std.mem.alignForward(u32, b.addr, alignment);
            const pad = start - b.addr;
            if (b.size < pad + size) continue;
            const rest = b.size - pad - size;
            const after: Block = .{ .addr = start + size, .size = rest };
            if (pad > 0) {
                b.size = pad;
                if (rest > 0) try self.free.insert(self.gpa, i + 1, after);
            } else if (rest > 0) {
                b.* = after;
            } else _ = self.free.orderedRemove(i);
            try self.used.put(self.gpa, start, size);
            @memset(try self.mem.slice(start, size), 0);
            return start;
        }
        return error.OutOfGuestMemory;
    }

    pub fn freeBlock(self: *Machine, addr: u32) void {
        const kv = self.used.fetchRemove(addr) orelse return;
        const size = kv.value;
        // Insert by address and merge with neighbours.
        var i: usize = 0;
        while (i < self.free.items.len and self.free.items[i].addr < addr) i += 1;
        self.free.insert(self.gpa, i, .{ .addr = addr, .size = size }) catch return;
        if (i + 1 < self.free.items.len and self.free.items[i].addr + self.free.items[i].size == self.free.items[i + 1].addr) {
            self.free.items[i].size += self.free.items[i + 1].size;
            _ = self.free.orderedRemove(i + 1);
        }
        if (i > 0 and self.free.items[i - 1].addr + self.free.items[i - 1].size == self.free.items[i].addr) {
            self.free.items[i - 1].size += self.free.items[i].size;
            _ = self.free.orderedRemove(i);
        }
    }

    /// An allocator over guest memory, for objects the guest sees: the
    /// host uses ordinary pointers into the guest block.
    pub fn allocator(self: *Machine) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = guestAlloc,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = guestFree,
        } };
    }

    fn guestAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const self: *Machine = @ptrCast(@alignCast(ctx));
        const a = self.alloc(@intCast(len), @intCast(@max(alignment.toByteUnits(), 16))) catch return null;
        return (self.mem.slice(a, @intCast(@max(len, 1))) catch return null).ptr;
    }

    fn guestFree(ctx: *anyopaque, buf: []u8, _: std.mem.Alignment, _: usize) void {
        const self: *Machine = @ptrCast(@alignCast(ctx));
        self.freeBlock(self.addressOf(buf.ptr));
    }

    /// The guest address of a host pointer into guest memory.
    pub fn addressOf(self: *const Machine, p: *const anyopaque) u32 {
        return self.mem.base + @as(u32, @intCast(@intFromPtr(p) - @intFromPtr(self.mem.bytes.ptr)));
    }

    /// A host pointer to guest address `a`.
    pub fn hostPointer(self: *const Machine, a: u32) usize {
        return @intFromPtr(self.mem.bytes.ptr) + (a -% self.mem.base);
    }

    pub fn blockSize(self: *const Machine, addr: u32) ?u32 {
        return self.used.get(addr);
    }

    fn realloc(self: *Machine, addr: u32, size: u32) Error!u32 {
        if (addr == 0) return self.alloc(size, 16);
        const old = self.used.get(addr) orelse return 0;
        if (size <= old) return addr;
        const new = try self.alloc(size, 16);
        @memcpy(try self.mem.slice(new, old), try self.mem.slice(addr, old));
        self.freeBlock(addr);
        return new;
    }

    // ------------------------------------------------------------ images

    /// Maps a DLL image into guest memory; `resolve` provides imports not
    /// from KERNEL32 (null: unresolved).
    pub fn loadImage(self: *Machine, arena: Allocator, name: []const u8, file: []const u8, extra: ?loader.Resolver) Error!*Loaded {
        if (self.heap_start != 0) return error.OutOfGuestMemory; // images first
        const Ctx = struct {
            m: *Machine,
            extra: ?loader.Resolver,
            fn resolve(ptr: *anyopaque, dll: []const u8, fname: ?[]const u8, ordinal: u16) ?u32 {
                const c: *@This() = @ptrCast(@alignCast(ptr));
                if (std.ascii.eqlIgnoreCase(dll, "kernel32.dll")) {
                    const n = fname orelse return null;
                    return c.m.kernel32(n);
                }
                if (c.extra) |e| return e.resolve(e.context, dll, fname, ordinal);
                return null;
            }
        };
        var ctx: Ctx = .{ .m = self, .extra = extra };
        const header = @import("../formats/pe.zig").parse(arena, file) catch return error.GuestFault;
        const size = std.mem.alignForward(u32, header.size_of_image, 0x10000);
        const end = memory_base + @as(u32, @intCast(self.mem.bytes.len));
        if (self.next_image + size > end) return error.OutOfGuestMemory;
        const base = self.next_image;
        const region = try self.mem.slice(base, size);
        const image = loader.mapImage(arena, file, region, base, .{ .context = &ctx, .resolve = Ctx.resolve }, false) catch return error.GuestFault;
        self.next_image += size;
        try self.images.append(self.gpa, .{ .name = name, .image = image });
        return &self.images.items[self.images.items.len - 1];
    }

    /// Runs an image's DllMain(PROCESS_ATTACH); returns its result.
    pub fn attach(self: *Machine, img: *const Loaded) Error!u32 {
        const entry = img.image.entryAddress() orelse return 1;
        return self.call(entry, &.{ img.image.base, 1, 0 }, null);
    }

    // ------------------------------------------------------------ KERNEL32

    /// The trap for a KERNEL32 export; one added later (`addTrap`, before
    /// loading) overrides the stand-in of the same name.
    fn kernel32(self: *Machine, name: []const u8) ?u32 {
        var i = self.traps.items.len;
        while (i > 1) {
            i -= 1;
            if (std.mem.eql(u8, self.traps.items[i].name, name)) return x86.trap_base + @as(u32, @intCast(i));
        }
        self.missing.append(self.gpa, name) catch {};
        return null;
    }

    fn registerKernel32(self: *Machine) Error!void {
        inline for (comptime std.meta.declarations(K32)) |name| {
            _ = try self.addTrap(name, @field(K32, name), null);
        }
    }
};

/// Stand-ins, by export name; each returns the argument bytes it pops
/// (stdcall) and leaves its result in EAX.
const K32 = struct {
    const M = Machine;
    fn ok(m: *M, v: u32, args: u32) u32 {
        m.cpu.regs[x86.EAX] = v;
        return args * 4;
    }

    pub fn GetVersion(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 0x0A28_0105, 0); // Windows XP 5.1, build 2600
    }
    pub fn GetVersionExA(m: *M, _: ?*anyopaque) Error!u32 {
        const p = try m.arg(0);
        try m.mem.write(u32, p + 4, 5);
        try m.mem.write(u32, p + 8, 1);
        try m.mem.write(u32, p + 12, 2600);
        try m.mem.write(u32, p + 16, 2); // VER_PLATFORM_WIN32_NT
        return ok(m, 1, 1);
    }
    pub fn GetCommandLineA(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, strings_addr, 0);
    }
    pub fn GetEnvironmentStrings(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, strings_addr + 0x80, 0);
    }
    pub fn GetEnvironmentStringsW(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, strings_addr + 0x80, 0);
    }
    pub fn FreeEnvironmentStringsA(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 1, 1);
    }
    pub fn FreeEnvironmentStringsW(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 1, 1);
    }
    pub fn GetEnvironmentVariableA(m: *M, _: ?*anyopaque) Error!u32 {
        m.last_error = 203; // ERROR_ENVVAR_NOT_FOUND
        return ok(m, 0, 3);
    }
    pub fn SetEnvironmentVariableA(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 1, 2);
    }
    pub fn GetStartupInfoA(m: *M, _: ?*anyopaque) Error!u32 {
        const p = try m.arg(0);
        @memset(try m.mem.slice(p, 68), 0);
        try m.mem.write(u32, p, 68);
        return ok(m, 0, 1);
    }
    pub fn GetStdHandle(m: *M, _: ?*anyopaque) Error!u32 {
        const which = try m.arg(0);
        return ok(m, 0x100 + (0 -% which), 1); // -10,-11,-12 -> 0x10a.. as handles
    }
    pub fn SetStdHandle(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 1, 2);
    }
    pub fn GetFileType(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 2, 1); // FILE_TYPE_CHAR
    }
    pub fn SetHandleCount(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, try m.arg(0), 1);
    }
    pub fn WriteFile(m: *M, _: ?*anyopaque) Error!u32 {
        const buf = try m.arg(1);
        const n = try m.arg(2);
        const written = try m.arg(3);
        m.log.appendSlice(m.gpa, try m.mem.slice(buf, n)) catch {};
        if (written != 0) try m.mem.write(u32, written, n);
        return ok(m, 1, 5);
    }
    pub fn FlushFileBuffers(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 1, 1);
    }
    pub fn SetFilePointer(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 0, 4);
    }
    pub fn CloseHandle(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 1, 1);
    }
    pub fn OutputDebugStringA(m: *M, _: ?*anyopaque) Error!u32 {
        m.log.appendSlice(m.gpa, try m.mem.cstr(try m.arg(0))) catch {};
        return ok(m, 0, 1);
    }
    pub fn GetModuleHandleA(m: *M, _: ?*anyopaque) Error!u32 {
        const p = try m.arg(0);
        if (p == 0) return ok(m, images_addr - 0x10000, 1); // "the executable"
        const name = try m.mem.cstr(p);
        for (m.images.items) |img| if (std.ascii.eqlIgnoreCase(img.name, name)) return ok(m, img.image.base, 1);
        if (std.ascii.startsWithIgnoreCase(name, "kernel32")) return ok(m, 0x7000_0000, 1);
        return ok(m, 0, 1);
    }
    pub fn GetModuleFileNameA(m: *M, _: ?*anyopaque) Error!u32 {
        const buf = try m.arg(1);
        const size = try m.arg(2);
        const name = "C:\\Armada2\\Armada2.exe";
        const n: u32 = @min(name.len, size -| 1);
        const dst = try m.mem.slice(buf, n + 1);
        @memcpy(dst[0..n], name[0..n]);
        dst[n] = 0;
        return ok(m, n, 3);
    }
    pub fn LoadLibraryA(m: *M, _: ?*anyopaque) Error!u32 {
        const name = try m.mem.cstr(try m.arg(0));
        if (std.ascii.startsWithIgnoreCase(name, "kernel32")) return ok(m, 0x7000_0000, 1);
        return ok(m, 0, 1);
    }
    pub fn GetProcAddress(m: *M, _: ?*anyopaque) Error!u32 {
        const module = try m.arg(0);
        const p = try m.arg(1);
        if (module != 0x7000_0000 or p < 0x10000) return ok(m, 0, 2);
        const name = try m.mem.cstr(p);
        for (m.traps.items, 0..) |t, i| if (i > 0 and std.mem.eql(u8, t.name, name)) return ok(m, x86.trap_base + @as(u32, @intCast(i)), 2);
        return ok(m, 0, 2);
    }
    pub fn GetCurrentThreadId(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 1, 0);
    }
    pub fn GetCurrentThread(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 0xffff_fffe, 0);
    }
    pub fn GetCurrentProcess(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 0xffff_ffff, 0);
    }
    pub fn GetLastError(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, m.last_error, 0);
    }
    pub fn SetLastError(m: *M, _: ?*anyopaque) Error!u32 {
        m.last_error = try m.arg(0);
        return ok(m, 0, 1);
    }
    pub fn Sleep(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 0, 1);
    }
    pub fn DebugBreak(_: *M, _: ?*anyopaque) Error!u32 {
        return error.GuestExited;
    }
    pub fn ExitProcess(_: *M, _: ?*anyopaque) Error!u32 {
        return error.GuestExited;
    }
    pub fn TerminateProcess(_: *M, _: ?*anyopaque) Error!u32 {
        return error.GuestExited;
    }
    pub fn FatalAppExitA(m: *M, _: ?*anyopaque) Error!u32 {
        m.log.appendSlice(m.gpa, m.mem.cstr(try m.arg(1)) catch "") catch {};
        return error.GuestExited;
    }
    pub fn UnhandledExceptionFilter(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 0, 1);
    }
    pub fn SetUnhandledExceptionFilter(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 0, 1);
    }
    pub fn SetConsoleCtrlHandler(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 1, 2);
    }
    pub fn RtlUnwind(m: *M, _: ?*anyopaque) Error!u32 {
        // No exceptions are raised in the guest, so nothing to unwind; the
        // registration chain is left to the caller.
        const frame = try m.arg(0);
        if (frame != 0) try m.mem.write(u32, tib_addr, frame);
        return ok(m, 0, 4);
    }
    pub fn IsBadReadPtr(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, @intFromBool(!m.mem.contains(try m.arg(0), @max(try m.arg(1), 1))), 2);
    }
    pub fn IsBadWritePtr(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, @intFromBool(!m.mem.contains(try m.arg(0), @max(try m.arg(1), 1))), 2);
    }
    pub fn IsBadCodePtr(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, @intFromBool(!m.mem.contains(try m.arg(0), 1)), 1);
    }
    pub fn InterlockedIncrement(m: *M, _: ?*anyopaque) Error!u32 {
        const p = try m.arg(0);
        const v = (try m.mem.read(u32, p)) +% 1;
        try m.mem.write(u32, p, v);
        return ok(m, v, 1);
    }
    pub fn InterlockedDecrement(m: *M, _: ?*anyopaque) Error!u32 {
        const p = try m.arg(0);
        const v = (try m.mem.read(u32, p)) -% 1;
        try m.mem.write(u32, p, v);
        return ok(m, v, 1);
    }
    pub fn InitializeCriticalSection(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 0, 1);
    }
    pub fn DeleteCriticalSection(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 0, 1);
    }
    pub fn EnterCriticalSection(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 0, 1);
    }
    pub fn LeaveCriticalSection(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 0, 1);
    }
    pub fn TlsAlloc(m: *M, _: ?*anyopaque) Error!u32 {
        for (0..m.tls.len) |i| {
            const bit = @as(u64, 1) << @intCast(i);
            if (m.tls_used & bit == 0) {
                m.tls_used |= bit;
                m.tls[i] = 0;
                return ok(m, @intCast(i), 0);
            }
        }
        return ok(m, 0xffff_ffff, 0);
    }
    pub fn TlsFree(m: *M, _: ?*anyopaque) Error!u32 {
        const i = try m.arg(0);
        if (i < m.tls.len) m.tls_used &= ~(@as(u64, 1) << @intCast(i));
        return ok(m, 1, 1);
    }
    pub fn TlsSetValue(m: *M, _: ?*anyopaque) Error!u32 {
        const i = try m.arg(0);
        if (i >= m.tls.len) return ok(m, 0, 2);
        m.tls[i] = try m.arg(1);
        return ok(m, 1, 2);
    }
    pub fn TlsGetValue(m: *M, _: ?*anyopaque) Error!u32 {
        const i = try m.arg(0);
        m.last_error = 0;
        return ok(m, if (i < m.tls.len) m.tls[i] else 0, 1);
    }
    pub fn HeapCreate(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 0x00ab_0000, 3);
    }
    pub fn HeapDestroy(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 1, 1);
    }
    pub fn HeapValidate(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 1, 3);
    }
    pub fn HeapAlloc(m: *M, _: ?*anyopaque) Error!u32 {
        const a = m.alloc(try m.arg(2), 16) catch 0;
        return ok(m, a, 3);
    }
    pub fn HeapFree(m: *M, _: ?*anyopaque) Error!u32 {
        m.freeBlock(try m.arg(2));
        return ok(m, 1, 3);
    }
    pub fn HeapReAlloc(m: *M, _: ?*anyopaque) Error!u32 {
        const flags = try m.arg(1);
        const addr = try m.arg(2);
        const size = try m.arg(3);
        // HEAP_REALLOC_IN_PLACE_ONLY: only if it fits.
        if (flags & 0x10 != 0) {
            const old = m.blockSize(addr) orelse 0;
            return ok(m, if (size <= old) addr else 0, 4);
        }
        return ok(m, m.realloc(addr, size) catch 0, 4);
    }
    pub fn VirtualAlloc(m: *M, _: ?*anyopaque) Error!u32 {
        const addr = try m.arg(0);
        const size = try m.arg(1);
        const kind = try m.arg(2);
        // Committing inside a block reserved before: it is already there.
        if (addr != 0 and kind & 0x2000 == 0) return ok(m, addr, 4);
        const a = m.alloc(std.mem.alignForward(u32, size, 0x1000), 0x10000) catch 0;
        return ok(m, a, 4);
    }
    pub fn VirtualFree(m: *M, _: ?*anyopaque) Error!u32 {
        const kind = try m.arg(2);
        if (kind & 0x8000 != 0) m.freeBlock(try m.arg(0)); // MEM_RELEASE
        return ok(m, 1, 3);
    }
    pub fn GetACP(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 1252, 0);
    }
    pub fn GetOEMCP(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 437, 0);
    }
    pub fn GetCPInfo(m: *M, _: ?*anyopaque) Error!u32 {
        const p = try m.arg(1);
        @memset(try m.mem.slice(p, 20), 0);
        try m.mem.write(u32, p, 1); // MaxCharSize
        try m.mem.write(u8, p + 4, '?');
        return ok(m, 1, 2);
    }
    pub fn IsValidCodePage(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 1, 1);
    }
    pub fn IsValidLocale(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 1, 2);
    }
    pub fn EnumSystemLocalesA(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 1, 2);
    }
    pub fn GetUserDefaultLCID(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 0x409, 0);
    }
    pub fn GetLocaleInfoA(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 0, 4);
    }
    pub fn GetLocaleInfoW(m: *M, _: ?*anyopaque) Error!u32 {
        return ok(m, 0, 4);
    }
    pub fn GetTimeZoneInformation(m: *M, _: ?*anyopaque) Error!u32 {
        @memset(try m.mem.slice(try m.arg(0), 172), 0);
        return ok(m, 0, 1);
    }
    pub fn GetStringTypeA(m: *M, _: ?*anyopaque) Error!u32 {
        // (locale, type, src, len, out)
        return stringType(m, try m.arg(2), try m.arg(3), try m.arg(4), 1, 5);
    }
    pub fn GetStringTypeW(m: *M, _: ?*anyopaque) Error!u32 {
        // (type, src, len, out)
        return stringType(m, try m.arg(1), try m.arg(2), try m.arg(3), 2, 4);
    }
    fn stringType(m: *M, src: u32, len_in: u32, out: u32, width: u32, args: u32) Error!u32 {
        var len = len_in;
        if (len == 0xffff_ffff) {
            len = 0;
            while ((if (width == 1) @as(u32, try m.mem.read(u8, src + len)) else try m.mem.read(u16, src + len * 2)) != 0) len += 1;
            len += 1;
        }
        var i: u32 = 0;
        while (i < len) : (i += 1) {
            const c: u32 = if (width == 1) try m.mem.read(u8, src + i) else try m.mem.read(u16, src + i * 2);
            var t: u16 = 0;
            if (c < 128) {
                const ch: u8 = @intCast(c);
                if (std.ascii.isUpper(ch)) t |= 0x001;
                if (std.ascii.isLower(ch)) t |= 0x002;
                if (std.ascii.isDigit(ch)) t |= 0x004;
                if (std.ascii.isWhitespace(ch)) t |= 0x008;
                if (std.ascii.isPunctuation(ch)) t |= 0x010;
                if (std.ascii.isControl(ch)) t |= 0x020;
                if (ch == ' ' or ch == '\t') t |= 0x040;
                if (std.ascii.isHex(ch)) t |= 0x080;
                if (std.ascii.isAlphabetic(ch)) t |= 0x100;
            }
            try m.mem.write(u16, out + i * 2, t);
        }
        return ok(m, 1, args);
    }
    pub fn LCMapStringA(m: *M, _: ?*anyopaque) Error!u32 {
        return lcMap(m, 1);
    }
    pub fn LCMapStringW(m: *M, _: ?*anyopaque) Error!u32 {
        return lcMap(m, 2);
    }
    fn lcMap(m: *M, width: u32) Error!u32 {
        // (locale, flags, src, srclen, dst, dstlen)
        const flags = try m.arg(1);
        const src = try m.arg(2);
        var len = try m.arg(3);
        const dst = try m.arg(4);
        const cap = try m.arg(5);
        if (len == 0xffff_ffff) {
            len = 0;
            while ((if (width == 1) @as(u32, try m.mem.read(u8, src + len)) else try m.mem.read(u16, src + len * 2)) != 0) len += 1;
            len += 1;
        }
        if (cap == 0) return ok(m, len, 6);
        if (cap < len) return ok(m, 0, 6);
        var i: u32 = 0;
        while (i < len) : (i += 1) {
            var c: u32 = if (width == 1) try m.mem.read(u8, src + i) else try m.mem.read(u16, src + i * 2);
            if (c < 128) {
                if (flags & 0x100 != 0) c = std.ascii.toLower(@intCast(c));
                if (flags & 0x200 != 0) c = std.ascii.toUpper(@intCast(c));
            }
            if (width == 1) try m.mem.write(u8, dst + i, @intCast(c)) else try m.mem.write(u16, dst + i * 2, @intCast(c));
        }
        return ok(m, len, 6);
    }
    pub fn CompareStringA(m: *M, _: ?*anyopaque) Error!u32 {
        return compare(m, 1);
    }
    pub fn CompareStringW(m: *M, _: ?*anyopaque) Error!u32 {
        return compare(m, 2);
    }
    fn compare(m: *M, width: u32) Error!u32 {
        // (locale, flags, s1, n1, s2, n2) -> 1 less, 2 equal, 3 greater
        const ignore_case = (try m.arg(1)) & 1 != 0;
        const s = [2]u32{ try m.arg(2), try m.arg(4) };
        var n = [2]u32{ try m.arg(3), try m.arg(5) };
        for (0..2) |k| if (n[k] == 0xffff_ffff) {
            n[k] = 0;
            while ((if (width == 1) @as(u32, try m.mem.read(u8, s[k] + n[k])) else try m.mem.read(u16, s[k] + n[k] * 2)) != 0) n[k] += 1;
        };
        var i: u32 = 0;
        while (i < @min(n[0], n[1])) : (i += 1) {
            var a: u32 = if (width == 1) try m.mem.read(u8, s[0] + i) else try m.mem.read(u16, s[0] + i * 2);
            var b: u32 = if (width == 1) try m.mem.read(u8, s[1] + i) else try m.mem.read(u16, s[1] + i * 2);
            if (ignore_case and a < 128 and b < 128) {
                a = std.ascii.toLower(@intCast(a));
                b = std.ascii.toLower(@intCast(b));
            }
            if (a != b) return ok(m, if (a < b) 1 else 3, 6);
        }
        return ok(m, if (n[0] < n[1]) 1 else if (n[0] > n[1]) 3 else 2, 6);
    }
    pub fn MultiByteToWideChar(m: *M, _: ?*anyopaque) Error!u32 {
        // (cp, flags, src, srclen, dst, dstlen): Latin-1 widening.
        const src = try m.arg(2);
        var len = try m.arg(3);
        const dst = try m.arg(4);
        const cap = try m.arg(5);
        if (len == 0xffff_ffff) len = @intCast((try m.mem.cstr(src)).len + 1);
        if (cap == 0) return ok(m, len, 6);
        if (cap < len) return ok(m, 0, 6);
        var i: u32 = 0;
        while (i < len) : (i += 1) try m.mem.write(u16, dst + i * 2, try m.mem.read(u8, src + i));
        return ok(m, len, 6);
    }
    pub fn WideCharToMultiByte(m: *M, _: ?*anyopaque) Error!u32 {
        // (cp, flags, src, srclen, dst, dstlen, default, used)
        const src = try m.arg(2);
        var len = try m.arg(3);
        const dst = try m.arg(4);
        const cap = try m.arg(5);
        if (len == 0xffff_ffff) {
            len = 0;
            while (try m.mem.read(u16, src + len * 2) != 0) len += 1;
            len += 1;
        }
        if (cap == 0) return ok(m, len, 8);
        if (cap < len) return ok(m, 0, 8);
        var i: u32 = 0;
        while (i < len) : (i += 1) {
            const c = try m.mem.read(u16, src + i * 2);
            try m.mem.write(u8, dst + i, if (c < 256) @intCast(c) else '?');
        }
        return ok(m, len, 8);
    }
};

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "emu: heap allocate, free and merge" {
    const m = try Machine.init(testing.allocator, 4 * 1024 * 1024);
    defer m.deinit();
    const a = try m.alloc(100, 16);
    const b = try m.alloc(200, 16);
    try testing.expect(b > a);
    m.freeBlock(a);
    m.freeBlock(b);
    try testing.expectEqual(@as(usize, 1), m.free.items.len);
    const c = try m.alloc(64, 16);
    try testing.expectEqual(a, c);
}

test "emu: guest calls a host trap and returns to the host" {
    const m = try Machine.init(testing.allocator, 4 * 1024 * 1024);
    defer m.deinit();
    const Host = struct {
        fn twice(mm: *Machine, _: ?*anyopaque) Error!u32 {
            mm.cpu.regs[x86.EAX] = (try mm.arg(0)) * 2;
            return 4; // stdcall, one argument
        }
    };
    const trap = try m.addTrap("twice", Host.twice, null);
    // f(x): push x; call [twice]; add eax,1; ret
    const code_addr = images_addr;
    var code = [_]u8{
        0xFF, 0x74, 0x24, 0x04, // push dword [esp+4]
        0xB8, 0, 0, 0, 0, // mov eax, trap
        0xFF, 0xD0, // call eax
        0x40, // inc eax
        0xC3, // ret
    };
    std.mem.writeInt(u32, code[5..9], trap, .little);
    @memcpy(try m.mem.slice(code_addr, code.len), &code);
    try testing.expectEqual(@as(u32, 43), try m.call(code_addr, &.{21}, null));
    // KERNEL32 stand-ins are registered by name.
    try testing.expect(m.kernel32("HeapAlloc") != null);
}
