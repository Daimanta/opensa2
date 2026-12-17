//! The `ScriptInterface` object handed to the mission scripts as `g_pSI`.
//!
//! The scripts call it through a vtable of 371 `thiscall` methods (this in
//! ECX, arguments on the stack, callee pops them). Its layout comes from
//! the user's own Armada2.exe and armada2.map at run time: the map names
//! `ScriptInterfaceImp`'s vtable and every method; the executable gives
//! the vtable's entries and, from each method's final `ret n`, how many
//! argument bytes it pops; the mangled name tells whether it returns a
//! float (in ST0) instead of EAX.
//!
//! In the 32-bit Windows build every slot gets a small machine-code thunk
//! that forwards (slot, this, arguments) to `dispatch`, which runs the
//! implemented methods and logs the rest.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const pe = @import("../formats/pe.zig");
const msvc_map = @import("../re/msvc_map.zig");
const emu = @import("emu.zig");
const x86 = @import("x86.zig");

/// The interface version the game passes to ScriptExtendInterface (the
/// scripts check for it).
pub const version: u32 = 0x33;

pub const Return = enum { int, float };

pub const Slot = struct {
    /// Method name (`AddDilithium`), from the mangled symbol.
    name: []const u8,
    /// The mangled symbol of the implementation (tells overloads apart).
    symbol: []const u8 = "",
    /// Bytes of arguments the method pops (`ret n`).
    arg_bytes: u16,
    ret: Return,
    /// Index into `Layout.classes` of the class this slot belongs to.
    class: u16 = 0,
    /// For methods returning a pointer to a class (`hot_int *`,
    /// `character *`): that class's name.
    ret_class: ?[]const u8 = null,
};

/// Classes whose objects the scripts receive and call: the interface
/// itself first, then the rule-variable types.
pub const class_names = [_][]const u8{ "ScriptInterfaceImp", "character", "dirty_int", "hot_float", "hot_int", "hot_type", "timer_int", "IIIE", "script", "SiegeFleet", "MoveFleet", "AttackFleet", "DefendFleet" };

pub const Class = struct {
    name: []const u8,
    /// Slots `first .. first + count` of `Layout.slots`.
    first: u32,
    count: u32,
};

pub const Layout = struct {
    slots: []Slot,
    classes: []Class,

    pub fn classIndex(self: *const Layout, name: []const u8) ?u16 {
        for (self.classes, 0..) |c, i| if (std.mem.eql(u8, c.name, name)) return @intCast(i);
        return null;
    }
};

pub const LayoutError = error{ NoVtable, BadExecutable } || pe.Error || Allocator.Error;

/// Reads the vtable layouts of `class_names` from the executable and map.
pub fn layout(arena: Allocator, exe: []const u8, map_text: []const u8) LayoutError!Layout {
    const map = try msvc_map.parse(arena, map_text);
    var funcs: std.ArrayList(u32) = .empty;
    var all: std.ArrayList(u32) = .empty;
    var names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    for (map.symbols) |s| {
        try all.append(arena, s.va);
        if (s.is_function) {
            try funcs.append(arena, s.va);
            try names.put(arena, s.va, s.name);
        }
    }
    std.mem.sort(u32, funcs.items, {}, std.sort.asc(u32));
    std.mem.sort(u32, all.items, {}, std.sort.asc(u32));
    const p = try pe.parse(arena, exe);
    const base = p.image_base;

    var slots: std.ArrayList(Slot) = .empty;
    var classes: std.ArrayList(Class) = .empty;
    for (class_names, 0..) |cname, ci| {
        var buf: [96]u8 = undefined;
        const vt_name = std.fmt.bufPrint(&buf, "??_7{s}@@6B@", .{cname}) catch unreachable;
        var vt: ?u32 = null;
        for (map.symbols) |sym| if (std.mem.eql(u8, sym.name, vt_name)) {
            vt = sym.va;
        };
        const vt_addr = vt orelse {
            if (ci == 0) return error.NoVtable;
            continue;
        };
        // The vtable ends at the next symbol in the map (the next vtable
        // or data item).
        var limit: u32 = vt_addr + 4 * 512;
        for (all.items) |a| if (a > vt_addr) {
            limit = a;
            break;
        };
        const first: u32 = @intCast(slots.items.len);
        var i: u32 = 0;
        while (vt_addr + i * 4 < limit) : (i += 1) {
            const off = pe.offsetOf(p.sections, vt_addr + i * 4 - base) orelse break;
            if (off + 4 > exe.len) break;
            var target = std.mem.readInt(u32, exe[off..][0..4], .little);
            // Incremental-link thunks: follow `jmp rel32`.
            if (pe.offsetOf(p.sections, target -% base)) |t_off| if (t_off + 5 <= exe.len and exe[t_off] == 0xe9) {
                target = target +% 5 +% std.mem.readInt(u32, exe[t_off + 1 ..][0..4], .little);
            };
            const mangled = names.get(target) orelse break;
            const start = pe.offsetOf(p.sections, target -% base) orelse return error.BadExecutable;
            var end_va = target + 0x10000;
            for (funcs.items) |f| if (f > target) {
                end_va = f;
                break;
            };
            const end = pe.offsetOf(p.sections, end_va -% base) orelse @min(start + 0x10000, exe.len);
            try slots.append(arena, .{
                .name = methodName(mangled),
                .symbol = mangled,
                // The mangled signature is exact; the final `ret n` is a
                // guess (functions ending in a jump have none).
                .arg_bytes = paramBytes(mangled) orelse retBytes(exe[start..@min(end, exe.len)]),
                .ret = returnKind(mangled),
                .class = @intCast(classes.items.len),
                .ret_class = returnClass(mangled),
            });
        }
        try classes.append(arena, .{ .name = cname, .first = first, .count = @as(u32, @intCast(slots.items.len)) - first });
    }
    if (classes.items.len == 0 or classes.items[0].count == 0) return error.NoVtable;
    return .{ .slots = slots.items, .classes = classes.items };
}

/// `...@@UAEPAVhot_int@@PAD@Z` (returns `hot_int *`) -> `hot_int`; also
/// references (`AAVIIIE@@` -> `IIIE`).
fn returnClass(mangled: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, mangled, "@@") orelse return null;
    const rest = mangled[at + 2 ..];
    if (rest.len < 7 or rest[2] != 'E' or !(std.mem.startsWith(u8, rest[3..], "PAV") or std.mem.startsWith(u8, rest[3..], "AAV"))) return null;
    const name = rest[6..];
    return name[0 .. std.mem.indexOf(u8, name, "@@") orelse return null];
}

/// `?AddDilithium@ScriptInterfaceImp@@UAEXHH@Z` -> `AddDilithium`.
fn methodName(mangled: []const u8) []const u8 {
    const s = if (mangled.len > 0 and mangled[0] == '?') mangled[1..] else mangled;
    return s[0 .. std.mem.indexOfScalar(u8, s, '@') orelse s.len];
}

/// Float/double returns come back in ST0. After `@@`, a virtual public
/// thiscall method is `UAE`/`UBE` followed by the return type: `M` float,
/// `N` double.
fn returnKind(mangled: []const u8) Return {
    const at = std.mem.indexOf(u8, mangled, "@@") orelse return .int;
    const rest = mangled[at + 2 ..];
    if (rest.len >= 4 and (rest[2] == 'E') and (rest[3] == 'M' or rest[3] == 'N')) return .float;
    return .int;
}

/// Bytes popped by the function's final `ret n` (0 for `ret`), skipping
/// trailing int3/nop padding.
/// Bytes of stack arguments a `__thiscall` member function pops, from its
/// MSVC-mangled name (`?AddShip@AIFleet@@UAEXH@Z` -> 4); null if the
/// signature has something this does not understand. A class returned by
/// value adds the hidden result pointer.
pub fn paramBytes(mangled: []const u8) ?u16 {
    const at = std.mem.indexOf(u8, mangled, "@@") orelse return null;
    var p: Parser = .{ .s = mangled[at + 2 ..] };
    // Access/kind, cv, calling convention: "UAE", "QBE", "MAE", ...
    if (p.s.len < 3 or p.s[2] != 'E') return null;
    p.i = 3;
    var total: u16 = 0;
    if (p.peek() == '?') {
        // Class returned by value: ?A V...@@ -> hidden pointer.
        p.i += 2;
        _ = p.typeSize(false) orelse return null;
        total += 4;
    } else _ = p.typeSize(false) orelse return null;
    if (p.peek() == 'X') return total; // (void)
    while (p.i < p.s.len and p.s[p.i] != '@' and p.s[p.i] != 'Z') {
        total += p.typeSize(true) orelse return null;
    }
    return total;
}

const Parser = struct {
    s: []const u8,
    i: usize = 0,
    /// Sizes of earlier multi-character parameter types (back-references).
    backrefs: [10]u16 = @splat(0),
    n_backrefs: usize = 0,

    fn peek(p: *const Parser) u8 {
        return if (p.i < p.s.len) p.s[p.i] else 0;
    }

    /// Size on the stack of the type at the cursor (and skips it).
    fn typeSize(p: *Parser, is_param: bool) ?u16 {
        const start = p.i;
        const c = p.peek();
        if (c == 0) return null;
        p.i += 1;
        const size: u16 = switch (c) {
            '0'...'9' => return p.backrefs[c - '0'],
            'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'M', 'X' => 4,
            'N' => 8,
            '_' => blk: {
                const d = p.peek();
                p.i += 1;
                break :blk switch (d) {
                    'N', 'W' => 4,
                    'J', 'K' => 8,
                    else => return null,
                };
            },
            'P', 'Q', 'A', 'B' => blk: {
                // Pointer/reference: cv letter, or 6 = function pointer.
                if (p.peek() == '6') {
                    p.i += 2; // 6, calling convention
                    _ = p.typeSize(false) orelse return null;
                    if (p.peek() == 'X') {
                        p.i += 1;
                    } else while (p.peek() != '@' and p.peek() != 'Z' and p.peek() != 0) {
                        _ = p.typeSize(true) orelse return null;
                    }
                    if (p.peek() == '@') p.i += 1;
                    if (p.peek() != 'Z') return null;
                    p.i += 1;
                } else {
                    p.i += 1;
                    _ = p.typeSize(false) orelse return null;
                }
                break :blk 4;
            },
            'V', 'U', 'T' => blk: {
                const end = std.mem.indexOfPos(u8, p.s, p.i, "@@") orelse return null;
                const name = p.s[p.i..end];
                p.i = end + 2;
                break :blk if (std.mem.eql(u8, name, "Vector3")) 12 else 4;
            },
            'W' => blk: {
                p.i += 1; // enum base type digit
                const end = std.mem.indexOfPos(u8, p.s, p.i, "@@") orelse return null;
                p.i = end + 2;
                break :blk 4;
            },
            else => return null,
        };
        if (is_param and p.i - start > 1 and p.n_backrefs < p.backrefs.len) {
            p.backrefs[p.n_backrefs] = size;
            p.n_backrefs += 1;
        }
        return size;
    }
};

test paramBytes {
    const cases = [_]struct { []const u8, ?u16 }{
        .{ "?AddShip@AIFleet@@UAEXH@Z", 4 },
        .{ "?Disband@AIFleet@@UAEXXZ", 0 },
        .{ "?SetFleetDestination@AIFleet@@UAEXVVector3@@@Z", 12 },
        .{ "?ProcessFleetAI@SiegeFleet@@UAEXM@Z", 4 },
        .{ "?GetDebugString@SiegeFleet@@UAEXPADH@Z", 8 },
        .{ "?Goto@ScriptInterfaceImp@@UAEXHPAD_NH@Z", 16 },
        .{ "?BuildObject@ScriptInterfaceImp@@UAEHPADH0H@Z", 16 },
        .{ "?BuildObject@ScriptInterfaceImp@@UAEHPADHHMMM@Z", 24 },
        .{ "?GetDistance@ScriptInterfaceImp@@UAEMAAH0@Z", 8 },
        .{ "?SetRelation@ScriptInterfaceImp@@UAEXHHW4eTeamRelation@@@Z", 12 },
        .{ "?GetMainEnemyBaseLocation@ScriptInterfaceImp@@UAE?AVVector3@@H@Z", 8 },
        .{ "?create_rule@IIIE@@UAEPAVrule@@P6AHXZP6AXXZPAD@Z", 12 },
        .{ "?create_rule@IIIE@@UAEPAVrule@@P6AHAAVcharacter@@@ZP6AX0@ZPAD@Z", 12 },
        .{ "?GetFactory@SiegeFleet@@UBEPBVAIFleetFactory@@XZ", 0 },
        .{ "??_GSiegeFleet@@UAEPAXI@Z", 4 },
    };
    for (cases) |c| try std.testing.expectEqual(c[1], paramBytes(c[0]));
}

fn retBytes(code: []const u8) u16 {
    var n = code.len;
    while (n > 0 and (code[n - 1] == 0xcc or code[n - 1] == 0x90)) n -= 1;
    if (n >= 3 and code[n - 3] == 0xc2) return std.mem.readInt(u16, code[n - 2 ..][0..2], .little);
    return 0;
}

// ------------------------------------------------------------ runtime object

/// Implemented methods; everything else returns 0 and is counted.
pub const Impl = struct {
    slots: []const Slot,
    classes: []const Class = &.{},
    /// Address of each class's vtable once built (0 = none).
    vtables: []u32 = &.{},
    calls: []u32,
    /// Called for every interface call: (slot index, args). Returns EAX (or
    /// the float's bits for float methods).
    /// Called for every method call: the slot, the object it was called
    /// on (`this`) and its arguments.
    handler: ?*const fn (ctx: ?*anyopaque, slot: u32, this: u32, args: [*]const u32) u32 = null,
    ctx: ?*anyopaque = null,
};

var active: ?*Impl = null;

pub fn activeImpl() ?*Impl {
    return active;
}

/// One slot's trap: which method of which interface.
const SlotTrap = struct { impl: *Impl, slot: u32 };

/// A method call from the DLLs (in the interpreter): `this` in ECX, the
/// arguments on the stack. Runs the handler, returns in EAX or ST0, and
/// pops the method's argument bytes (thiscall).
fn slotCall(m: *emu.Machine, ctx: ?*anyopaque) emu.Error!u32 {
    const t: *SlotTrap = @ptrCast(@alignCast(ctx.?));
    const impl = t.impl;
    const s = impl.slots[t.slot];
    const this = m.cpu.regs[x86.ECX];
    const args: [*]const u32 = @ptrFromInt(m.hostPointer(m.cpu.regs[x86.ESP] +% 4));
    if (t.slot < impl.calls.len) impl.calls[t.slot] +%= 1;
    const r = if (impl.handler) |h| h(impl.ctx, t.slot, this, args) else 0;
    if (s.ret == .float) {
        m.cpu.fpush(@as(f32, @bitCast(r)));
    } else m.cpu.regs[x86.EAX] = r;
    return s.arg_bytes;
}

/// Builds the interface in the interpreter's memory: the interface object
/// (its vtable pointer first) and every class's vtable, whose entries are
/// traps that run `impl.handler`. Fills `impl.vtables`; returns the
/// interface object's address (`g_pSI`).
pub fn build(arena: Allocator, m: *emu.Machine, impl: *Impl) !u32 {
    active = impl;
    const n: u32 = @intCast(impl.slots.len);
    const vtables = try m.alloc(n * 4 + 4, 16);
    const traps = try arena.alloc(SlotTrap, n);
    for (impl.slots, 0..) |s, i| {
        traps[i] = .{ .impl = impl, .slot = @intCast(i) };
        const addr = try m.addTrap(s.name, slotCall, &traps[i]);
        try m.mem.write(u32, vtables + @as(u32, @intCast(i)) * 4, addr);
    }
    for (impl.classes, 0..) |cl, ci| {
        if (ci < impl.vtables.len) impl.vtables[ci] = if (cl.count > 0) vtables + cl.first * 4 else 0;
    }
    const object = try m.alloc(64, 16);
    try m.mem.write(u32, object, if (impl.vtables.len > 0) impl.vtables[0] else vtables);
    return object;
}

const testing = std.testing;

test "return kinds, names and ret sizes" {
    try testing.expectEqualStrings("AddDilithium", methodName("?AddDilithium@ScriptInterfaceImp@@UAEXHH@Z"));
    try testing.expectEqual(Return.float, returnKind("?GetFloat@ScriptInterfaceImp@@UAEMH@Z"));
    try testing.expectEqual(Return.int, returnKind("?GetInt@ScriptInterfaceImp@@UAEHH@Z"));
    try testing.expectEqual(@as(u16, 8), retBytes(&.{ 0x5d, 0xc2, 0x08, 0x00, 0xcc, 0xcc }));
    try testing.expectEqual(@as(u16, 0), retBytes(&.{ 0x5d, 0xc3, 0xcc }));
}

test "interface calls from the interpreter reach the handler" {
    const slots = [_]Slot{ .{ .name = "Half", .arg_bytes = 4, .ret = .float }, .{ .name = "Count", .arg_bytes = 0, .ret = .int } };
    var calls: [2]u32 = @splat(0);
    const H = struct {
        fn handle(_: ?*anyopaque, slot: u32, _: u32, args: [*]const u32) u32 {
            return if (slot == 0) @bitCast(@as(f32, @floatFromInt(args[0])) / 2) else 7;
        }
    };
    var impl: Impl = .{ .slots = &slots, .calls = &calls, .handler = H.handle };
    const m = try emu.Machine.init(testing.allocator, 4 * 1024 * 1024);
    defer m.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const obj = try build(arena_state.allocator(), m, &impl);
    const vt = try m.mem.read(u32, obj);
    // Call slot 1 then slot 0 (9) as thiscall from a host->guest call.
    try testing.expectEqual(@as(u32, 7), try m.call(try m.mem.read(u32, vt + 4), &.{}, obj));
    try testing.expectEqual(@as(f32, 4.5), try m.callFloat(try m.mem.read(u32, vt), &.{9}, obj));
}
