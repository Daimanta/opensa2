//! Where the mission DLLs' memory is: the x86 interpreter's guest block.
//! The host keeps ordinary pointers into it; these translate them to and
//! from the 32-bit addresses the DLLs use. One mission runs at a time.

const std = @import("std");
const emu = @import("emu.zig");

/// The machine running the mission DLLs (set by `host.Mission.load`).
/// Null in tests that use host pointers that fit 32 bits.
pub var machine: ?*emu.Machine = null;

/// The guest address of host pointer `p` (which points into guest memory).
pub fn addr(p: anytype) u32 {
    if (machine) |m| return m.addressOf(@ptrCast(p));
    // Without a machine (unit tests) addresses only identify objects.
    return @truncate(@intFromPtr(p));
}

/// A host pointer of type `T` to guest address `a`.
pub fn ptr(comptime T: type, a: u32) T {
    if (machine) |m| return @ptrFromInt(m.hostPointer(a));
    return @ptrFromInt(a);
}

/// The NUL-terminated string at guest address `a` ("" if invalid).
pub fn cstr(a: u32) []const u8 {
    if (a == 0) return "";
    if (machine) |m| return m.mem.cstr(a) catch "";
    return std.mem.sliceTo(@as([*:0]const u8, @ptrFromInt(a)), 0);
}

/// Allocator for objects the DLLs see (`fallback` without a machine).
pub fn allocator(fallback: std.mem.Allocator) std.mem.Allocator {
    if (machine) |m| return m.allocator();
    return fallback;
}
