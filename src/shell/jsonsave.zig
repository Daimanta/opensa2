//! Saved games as JSON, driven by the types themselves like
//! armada.serial (whose rules it shares: `serial_skip`, `serial_arena`,
//! allocators and function pointers left out, lists and maps owned by a
//! struct's `gpa`).
//!
//! - Structs are objects keyed by field name. Reading fills the value in
//!   place: a field the save lacks keeps what it has (the type's default
//!   for a new value), and a key the type no longer has is ignored, so
//!   adding or dropping a field needs no migration.
//! - Floats are written in their shortest exact decimal form and read
//!   back from that text, so a loaded game goes on bit for bit the same;
//!   NaN and infinities are the strings "nan", "inf" and "-inf".
//! - Enums by name (an unnamed value of a non-exhaustive enum as a
//!   number); tagged unions as `{"tag": payload}`; optionals as null or
//!   the value; tuples, arrays, slices and lists as arrays; maps as
//!   arrays of `[key, value]`.
//! - Bytes (`[N]u8`, `[]u8`) as a string when they are UTF-8, else as
//!   `{"base64": "..."}`.
//! - Single-item pointers name their target through the context:
//!   `ctx.jsonPtr(T, p)` gives a `PtrId` (a name or an index) and
//!   `ctx.jsonFromPtr(T, id)` finds it again.
//!
//! Numbers are read with `parse_numbers = false` (`parse`), so integers
//! and floats are parsed from their text with the type they are read into.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Stringify = std.json.Stringify;
const serial = @import("serial.zig");

pub const Error = serial.Error;

/// What a pointer is saved as.
pub const PtrId = union(enum) {
    name: []const u8,
    index: u32,
};

/// Parses `bytes` (one JSON value) into a tree in `arena`, numbers kept
/// as text.
pub fn parse(arena: Allocator, bytes: []const u8) Error!Value {
    return std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .parse_numbers = false, .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadSave,
    };
}

pub fn write(jw: *Stringify, ctx: anytype, value: anytype) Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .void => try jw.write(null),
        .bool => try jw.write(value),
        .int => try jw.print("{d}", .{value}),
        .float => try writeFloat(jw, value),
        .@"enum" => |e| {
            if (e.mode == .nonexhaustive) {
                inline for (e.field_names) |n| {
                    if (value == @field(T, n)) return jw.write(n);
                }
                return jw.print("{d}", .{@backingInt(value)});
            }
            try jw.write(@tagName(value));
        },
        .optional => if (value) |v| try write(jw, ctx, v) else try jw.write(null),
        .array => |a| {
            if (a.child == u8) return writeBytes(jw, &value);
            try jw.beginArray();
            for (value) |v| try write(jw, ctx, v);
            try jw.endArray();
        },
        .pointer => |p| switch (p.size) {
            .one => switch (try ctx.jsonPtr(p.child, value)) {
                .name => |n| try jw.write(n),
                .index => |i| try jw.print("{d}", .{i}),
            },
            .slice => {
                if (p.child == u8) return writeBytes(jw, value);
                try jw.beginArray();
                for (value) |v| try write(jw, ctx, v);
                try jw.endArray();
            },
            else => @compileError("cannot save " ++ @typeName(T)),
        },
        .@"struct" => |s| {
            if (comptime serial.isList(T)) return write(jw, ctx, value.items);
            if (comptime serial.isMap(T)) {
                try jw.beginArray();
                var it = value.iterator();
                while (it.next()) |kv| {
                    try jw.beginArray();
                    try write(jw, ctx, kv.key_ptr.*);
                    try write(jw, ctx, kv.value_ptr.*);
                    try jw.endArray();
                }
                return jw.endArray();
            }
            if (s.is_tuple) {
                try jw.beginArray();
                inline for (s.field_names) |name| try write(jw, ctx, @field(value, name));
                return jw.endArray();
            }
            try jw.beginObject();
            inline for (s.field_names, s.field_types) |name, F| {
                if (comptime serial.skipped(T, name) or serial.alwaysSkipped(F)) continue;
                try jw.objectField(name);
                try write(jw, ctx, @field(value, name));
            }
            try jw.endObject();
        },
        .@"union" => |u| {
            if (u.tag_type == null) @compileError("cannot save untagged " ++ @typeName(T));
            try jw.beginObject();
            switch (value) {
                inline else => |payload, tag| {
                    try jw.objectField(@tagName(tag));
                    try write(jw, ctx, payload);
                },
            }
            try jw.endObject();
        },
        else => @compileError("cannot save " ++ @typeName(T)),
    }
}

fn writeFloat(jw: *Stringify, v: anytype) Error!void {
    if (std.math.isNan(v)) return jw.write("nan");
    if (std.math.isInf(v)) return jw.write(if (v > 0) "inf" else "-inf");
    const a = @abs(v);
    // Plain decimals where they stay short, else with an exponent; both
    // the shortest text that reads back as exactly `v`.
    if (a == 0 or (a >= 1e-5 and a < 1e15)) try jw.print("{d}", .{v}) else try jw.print("{e}", .{v});
}

fn writeBytes(jw: *Stringify, bytes: []const u8) Error!void {
    if (std.unicode.utf8ValidateSlice(bytes)) return jw.write(bytes);
    try jw.beginObject();
    try jw.objectField("base64");
    try jw.beginWriteRaw();
    const enc = std.base64.standard.Encoder;
    var buf: [256]u8 = undefined;
    try jw.writer.writeByte('"');
    var i: usize = 0;
    while (i < bytes.len) : (i += 189) {
        const chunk = bytes[i..@min(i + 189, bytes.len)];
        try jw.writer.writeAll(enc.encode(&buf, chunk));
    }
    try jw.writer.writeByte('"');
    jw.endWriteRaw();
    try jw.endObject();
}

/// Bytes saved by writeBytes, in `arena`.
fn readBytes(arena: Allocator, v: Value) Error![]u8 {
    switch (v) {
        .string => |s| return arena.dupe(u8, s),
        .object => |o| {
            const b = o.get("base64") orelse return error.BadSave;
            if (b != .string) return error.BadSave;
            const dec = std.base64.standard.Decoder;
            const n = dec.calcSizeForSlice(b.string) catch return error.BadSave;
            const out = try arena.alloc(u8, n);
            dec.decode(out, b.string) catch return error.BadSave;
            return out;
        },
        else => return error.BadSave,
    }
}

fn number(v: Value) Error![]const u8 {
    return switch (v) {
        .number_string => |s| s,
        .string => |s| s,
        else => error.BadSave,
    };
}

/// Reads `v` into `ptr`, which must point to a valid value (fields the
/// save lacks, and skipped ones, keep theirs).
pub fn readInto(v: Value, ctx: anytype, ptr: anytype) Error!void {
    const T = @typeInfo(@TypeOf(ptr)).pointer.child;
    switch (@typeInfo(T)) {
        .void => {},
        .bool => ptr.* = switch (v) {
            .bool => |b| b,
            else => return error.BadSave,
        },
        .int => ptr.* = std.fmt.parseInt(T, try number(v), 10) catch return error.BadSave,
        .float => {
            const s = try number(v);
            if (v == .string) {
                ptr.* = if (std.mem.eql(u8, s, "nan")) std.math.nan(T) else if (std.mem.eql(u8, s, "inf")) std.math.inf(T) else if (std.mem.eql(u8, s, "-inf")) -std.math.inf(T) else return error.BadSave;
            } else ptr.* = std.fmt.parseFloat(T, s) catch return error.BadSave;
        },
        .@"enum" => |e| switch (v) {
            .string => |s| ptr.* = std.meta.stringToEnum(T, s) orelse return error.BadSave,
            .number_string => |s| {
                const raw = std.fmt.parseInt(e.tag_type, s, 10) catch return error.BadSave;
                ptr.* = std.enums.fromInt(T, raw) orelse return error.BadSave;
            },
            else => return error.BadSave,
        },
        .optional => |o| {
            if (v == .null) {
                ptr.* = null;
            } else {
                if (ptr.* == null) ptr.* = try serial.fresh(o.child, ctx);
                try readInto(v, ctx, &ptr.*.?);
            }
        },
        .array => |a| {
            if (a.child == u8) {
                const b = try readBytes(ctx.arena, v);
                if (b.len != a.len) return error.BadSave;
                @memcpy(ptr, b);
                return;
            }
            if (v != .array or v.array.items.len != a.len) return error.BadSave;
            for (ptr, v.array.items) |*x, item| try readInto(item, ctx, x);
        },
        .pointer => |p| switch (p.size) {
            .one => {
                const id: PtrId = switch (v) {
                    .string => |s| .{ .name = s },
                    .number_string => |s| .{ .index = std.fmt.parseInt(u32, s, 10) catch return error.BadSave },
                    else => return error.BadSave,
                };
                const target = try ctx.jsonFromPtr(p.child, id);
                ptr.* = if (p.attrs.@"const") target else @constCast(target);
            },
            .slice => {
                if (p.child == u8) {
                    ptr.* = try readBytes(ctx.arena, v);
                    return;
                }
                if (v != .array) return error.BadSave;
                const s = try ctx.arena.alloc(p.child, v.array.items.len);
                for (s, v.array.items) |*x, item| {
                    x.* = try serial.fresh(p.child, ctx);
                    try readInto(item, ctx, x);
                }
                ptr.* = s;
            },
            else => @compileError("cannot load " ++ @typeName(T)),
        },
        .@"struct" => |s| {
            if (comptime serial.isList(T)) {
                const E = @typeInfo(@FieldType(T, "items")).pointer.child;
                if (v != .array) return error.BadSave;
                for (ptr.items) |*old| serial.release(ctx, old);
                ptr.clearRetainingCapacity();
                try ptr.ensureTotalCapacity(ctx.gpa, v.array.items.len);
                for (v.array.items) |item| {
                    var x = try serial.fresh(E, ctx);
                    try readInto(item, ctx, &x);
                    ptr.appendAssumeCapacity(x);
                }
            } else if (comptime serial.isMap(T)) {
                const K = @FieldType(T.KV, "key");
                const V = @FieldType(T.KV, "value");
                if (v != .array) return error.BadSave;
                var old = ptr.iterator();
                while (old.next()) |kv| serial.release(ctx, kv.value_ptr);
                ptr.clearRetainingCapacity();
                for (v.array.items) |pair| {
                    if (pair != .array or pair.array.items.len != 2) return error.BadSave;
                    var k = try serial.fresh(K, ctx);
                    try readInto(pair.array.items[0], ctx, &k);
                    var x = try serial.fresh(V, ctx);
                    try readInto(pair.array.items[1], ctx, &x);
                    try ptr.put(ctx.gpa, k, x);
                }
            } else if (s.is_tuple) {
                if (v != .array or v.array.items.len != s.field_names.len) return error.BadSave;
                inline for (s.field_names, 0..) |name, i| try readInto(v.array.items[i], ctx, &@field(ptr.*, name));
            } else {
                if (v != .object) return error.BadSave;
                const sub = serial.owner(ctx, ptr);
                inline for (s.field_names, s.field_types) |name, F| {
                    if (comptime serial.skipped(T, name) or serial.alwaysSkipped(F)) continue;
                    if (v.object.get(name)) |field| try readInto(field, sub, &@field(ptr.*, name));
                }
            }
        },
        .@"union" => |u| {
            if (u.tag_type == null) @compileError("cannot load untagged " ++ @typeName(T));
            if (v != .object or v.object.count() != 1) return error.BadSave;
            const key = v.object.keys()[0];
            const tag = std.meta.stringToEnum(u.tag_type.?, key) orelse return error.BadSave;
            switch (tag) {
                inline else => |t| {
                    const P = @FieldType(T, @tagName(t));
                    var payload = try serial.fresh(P, ctx);
                    try readInto(v.object.values()[0], ctx, &payload);
                    ptr.* = @unionInit(T, @tagName(t), payload);
                },
            }
        },
        else => @compileError("cannot load " ++ @typeName(T)),
    }
}

// ------------------------------------------------------------ migration

/// Helpers for migration steps, which edit the parsed save.
pub const edit = struct {
    /// The object at `path` (keys) under `v`, or null.
    pub fn at(v: *Value, path: []const []const u8) ?*Value {
        var cur = v;
        for (path) |k| {
            if (cur.* != .object) return null;
            cur = cur.object.getPtr(k) orelse return null;
        }
        return cur;
    }

    /// Renames field `from` of object `v` to `to` (nothing if absent);
    /// `arena` is the one the save was parsed into.
    pub fn rename(arena: Allocator, v: *Value, from: []const u8, to: []const u8) Error!void {
        if (v.* != .object) return;
        const x = v.object.fetchOrderedRemove(from) orelse return;
        try v.object.put(arena, to, x.value);
    }

    /// Calls `f(ctx, item)` for each element of the array `v`.
    pub fn each(v: *Value, ctx: anytype, f: anytype) Error!void {
        if (v.* != .array) return;
        for (v.array.items) |*item| try f(ctx, item);
    }
};

const testing = std.testing;

const TestCtx = struct {
    arena: Allocator,
    gpa: Allocator,
    names: []const []const u8 = &.{},
    pub fn jsonPtr(self: TestCtx, comptime T: type, p: *const T) Error!PtrId {
        _ = self;
        return .{ .name = p.* };
    }
    pub fn jsonFromPtr(self: TestCtx, comptime T: type, id: PtrId) Error!*const T {
        for (self.names) |*n| if (std.mem.eql(u8, n.*, id.name)) return n;
        return error.BadSave;
    }
};

test "round trip" {
    const Kind = enum(u8) { a, b, c };
    const Open = enum(u8) { x, _ };
    const Inner = struct { x: f32 = 1, kind: Kind = .b, tag: ?u16 = null };
    const Thing = struct {
        id: u32,
        big: u64 = 0,
        neg: i64 = 0,
        name: []const u8,
        raw: [4]u8 = .{ 0xff, 0, 1, 2 },
        inner: Inner = .{},
        list: std.ArrayList(Inner) = .empty,
        map: std.AutoHashMapUnmanaged(u32, u8) = .empty,
        grid: [2][3]i16 = @splat(@splat(0)),
        u: union(enum) { none, n: i32, v: [3]f32 } = .none,
        pair: struct { u8, f64 } = .{ 0, 0 },
        open: Open = .x,
        odd: f32 = 0,
        tiny: f64 = 0,
        ref: ?*const []const u8 = null,
        cache: u32 = 7,
        pub const serial_skip = .{"cache"};
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const names = [_][]const u8{ "alpha", "beta" };
    const ctx: TestCtx = .{ .arena = arena_state.allocator(), .gpa = testing.allocator, .names = &names };

    var a: Thing = .{ .id = 42, .big = std.math.maxInt(u64), .neg = std.math.minInt(i64), .name = "enterprise", .u = .{ .v = .{ 1, 2, 3 } }, .pair = .{ 9, 0.1 }, .open = @fromBackingInt(@intCast(77)), .odd = 0.1 + 0.2, .tiny = -3.5e-300, .ref = &names[1], .cache = 99 };
    defer a.list.deinit(testing.allocator);
    defer a.map.deinit(testing.allocator);
    try a.list.append(testing.allocator, .{ .x = std.math.inf(f32), .kind = .c, .tag = 9 });
    try a.list.append(testing.allocator, .{ .x = std.math.nan(f32) });
    try a.map.put(testing.allocator, 5, 6);
    a.grid[1][2] = -3;

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var jw: Stringify = .{ .writer = &out.writer };
    try write(&jw, ctx, a);

    var b: Thing = .{ .id = 0, .name = "" };
    defer b.list.deinit(testing.allocator);
    defer b.map.deinit(testing.allocator);
    try readInto(try parse(ctx.arena, out.written()), ctx, &b);
    try testing.expectEqual(@as(u32, 42), b.id);
    try testing.expectEqual(a.big, b.big);
    try testing.expectEqual(a.neg, b.neg);
    try testing.expectEqualStrings("enterprise", b.name);
    try testing.expectEqualSlices(u8, &a.raw, &b.raw);
    try testing.expectEqual(@as(usize, 2), b.list.items.len);
    try testing.expectEqual(Kind.c, b.list.items[0].kind);
    try testing.expect(std.math.isInf(b.list.items[0].x));
    try testing.expect(std.math.isNan(b.list.items[1].x));
    try testing.expectEqual(@as(?u16, 9), b.list.items[0].tag);
    try testing.expectEqual(@as(u8, 6), b.map.get(5).?);
    try testing.expectEqual(@as(i16, -3), b.grid[1][2]);
    try testing.expectEqual(@as(f32, 3), b.u.v[2]);
    try testing.expectEqual(a.pair, b.pair);
    try testing.expectEqual(@as(u8, 77), @backingInt(b.open));
    // Bit for bit.
    try testing.expectEqual(@as(u32, @bitCast(a.odd)), @as(u32, @bitCast(b.odd)));
    try testing.expectEqual(@as(u64, @bitCast(a.tiny)), @as(u64, @bitCast(b.tiny)));
    try testing.expect(b.ref.? == &names[1]);
    // Skipped: kept.
    try testing.expectEqual(@as(u32, 7), b.cache);
}

test "a field the save lacks keeps its default; unknown keys are ignored" {
    const New = struct { a: u32 = 0, added: f32 = 2.5, nested: struct { q: bool = true } = .{} };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const ctx: TestCtx = .{ .arena = arena_state.allocator(), .gpa = testing.allocator };
    var n: New = .{};
    try readInto(try parse(ctx.arena, "{\"a\": 3, \"gone\": [1, 2], \"nested\": {}}"), ctx, &n);
    try testing.expectEqual(@as(u32, 3), n.a);
    try testing.expectEqual(@as(f32, 2.5), n.added);
    try testing.expect(n.nested.q);
}

test "edit helpers rename fields for migrations" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var v = try parse(arena_state.allocator(), "{\"world\": {\"old\": 5}}");
    const w = edit.at(&v, &.{"world"}).?;
    try edit.rename(arena_state.allocator(), w, "old", "new");
    const S = struct { world: struct { new: u8 = 0 } = .{} };
    var s: S = .{};
    const ctx: TestCtx = .{ .arena = arena_state.allocator(), .gpa = testing.allocator };
    try readInto(v, ctx, &s);
    try testing.expectEqual(@as(u8, 5), s.world.new);
}
