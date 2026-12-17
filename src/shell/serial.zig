//! The rules saved games follow, shared by armada.jsonsave (which writes
//! and reads them): which values a type's fields hold and who owns them.
//!
//! A struct may declare `pub const serial_skip = .{ "field", ... };` to
//! leave fields out (allocators, caches rebuilt on load, pointers to
//! loaded assets); reading fills an existing value in place, so skipped
//! fields keep what they had. Fields of type `std.mem.Allocator` and
//! function pointers are always skipped. Slices read back are allocated
//! with `ctx.arena`, lists and maps with `ctx.gpa` (or the struct's own
//! allocator: `owner`).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ EndOfStream, ReadFailed, WriteFailed, OutOfMemory, BadSave };

pub fn isList(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasField(T, "items") and @hasField(T, "capacity") and @hasDecl(T, "ensureTotalCapacity");
}

pub fn isMap(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "getOrPut") and @hasDecl(T, "iterator") and @hasDecl(T, "KV");
}

pub fn skipped(comptime T: type, comptime name: []const u8) bool {
    @setEvalBranchQuota(100_000);
    if (!@hasDecl(T, "serial_skip")) return false;
    inline for (T.serial_skip) |s| {
        if (comptime std.mem.eql(u8, s, name)) return true;
    }
    return false;
}

pub fn alwaysSkipped(comptime F: type) bool {
    if (F == Allocator) return true;
    return switch (@typeInfo(F)) {
        .@"fn" => true,
        .pointer => |p| @typeInfo(p.child) == .@"fn" or p.child == anyopaque,
        .optional => |o| alwaysSkipped(o.child),
        else => false,
    };
}

/// A struct with a `gpa: Allocator` field (or else an `arena: Allocator`
/// one) owns its lists and maps with it: they are read and freed with that
/// allocator, not the context's. One
/// that declares `serial_arena` keeps them in an arena: they are read
/// into `ctx.arena` and never freed one by one.
pub fn owner(ctx: anytype, ptr: anytype) @TypeOf(ctx) {
    const T = @typeInfo(@TypeOf(ptr)).pointer.child;
    var sub = ctx;
    if (comptime @hasDecl(T, "serial_arena")) {
        sub.gpa = ctx.arena;
    } else if (comptime @hasField(T, "gpa") and @FieldType(T, "gpa") == Allocator and @hasField(@TypeOf(ctx), "gpa")) {
        sub.gpa = ptr.gpa;
    } else if (comptime @hasField(T, "arena") and @FieldType(T, "arena") == Allocator and @hasField(@TypeOf(ctx), "gpa")) sub.gpa = ptr.arena;
    return sub;
}

/// Frees the lists and maps a value owns (with `ctx.gpa`), before the
/// value is dropped for one read from the save. Slices are left alone:
/// those read back live in `ctx.arena`.
pub fn release(ctx: anytype, ptr: anytype) void {
    const T = @typeInfo(@TypeOf(ptr)).pointer.child;
    switch (@typeInfo(T)) {
        .optional => if (ptr.*) |*v| release(ctx, v),
        .array => for (ptr) |*v| release(ctx, v),
        .@"union" => |u| if (u.tag_type != null) switch (ptr.*) {
            inline else => |*v| release(ctx, v),
        },
        .@"struct" => |s| {
            if (comptime @hasDecl(T, "serial_arena")) return;
            if (comptime isList(T)) {
                for (ptr.items) |*v| release(ctx, v);
                ptr.deinit(ctx.gpa);
                ptr.* = .empty;
            } else if (comptime isMap(T)) {
                var it = ptr.iterator();
                while (it.next()) |kv| release(ctx, kv.value_ptr);
                ptr.deinit(ctx.gpa);
                ptr.* = .empty;
            } else {
                const sub = owner(ctx, ptr);
                inline for (s.field_names, s.field_types) |name, F| {
                    if (comptime skipped(T, name) or alwaysSkipped(F)) continue;
                    release(sub, &@field(ptr.*, name));
                }
            }
        },
        else => {},
    }
}

/// A value to read into: the type's defaults where it has them, zero
/// otherwise. Skipped fields of a new value get these too.
pub fn fresh(comptime T: type, ctx: anytype) Error!T {
    _ = ctx;
    return switch (@typeInfo(T)) {
        .@"struct" => |s| blk: {
            var v: T = undefined;
            inline for (s.field_names, s.field_types, s.field_attrs) |name, F, attrs| {
                if (comptime attrs.defaultValue(F)) |d| {
                    @field(v, name) = d;
                } else @field(v, name) = try fresh(F, {});
            }
            break :blk v;
        },
        .optional => null,
        .pointer => |p| switch (p.size) {
            .slice => &.{},
            else => @ptrFromInt(std.mem.alignBackward(usize, std.math.maxInt(usize), @alignOf(p.child))),
        },
        .@"union" => |u| @unionInit(T, u.field_names[0], try fresh(u.field_types[0], {})),
        .@"enum" => |e| @fromBackingInt(@intCast(e.field_values[0])),
        .array => |a| blk: {
            var v: T = undefined;
            for (&v) |*x| x.* = try fresh(a.child, {});
            break :blk v;
        },
        .bool => false,
        .int, .float => 0,
        .void => {},
        else => std.mem.zeroes(T),
    };
}
