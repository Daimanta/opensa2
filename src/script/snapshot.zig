//! Saving and loading a running mission: the world, the mission script's
//! machine (its memory, registers and heap), the rule engine, the host's
//! script state and the game's script-side state. Written as JSON with
//! armada.jsonsave; loading fills a mission that was just started the same
//! way (same map, same DLLs at the same addresses), so what the install
//! and the map give is not saved.

const std = @import("std");
const Allocator = std.mem.Allocator;
const serial = @import("../shell/serial.zig");
const jsonsave = @import("../shell/jsonsave.zig");
const Value = std.json.Value;
const Stringify = std.json.Stringify;
const sim = @import("../sim/world.zig");
const types = @import("../sim/types.zig");
const aip = @import("../sim/aip.zig");
const bzn = @import("../formats/bzn.zig");
const emu = @import("emu.zig");
const rules = @import("rules.zig");
const host = @import("host.zig");
const game_mod = @import("game.zig");

pub const Error = serial.Error;

/// Names pointers: object types by ODF, AI plans and map paths by index,
/// rule-engine objects (which live in the script machine's memory) by
/// guest address.
pub const Ctx = struct {
    arena: Allocator,
    gpa: Allocator,
    table: ?*types.Table = null,
    machine: ?*emu.Machine = null,
    game: ?*game_mod.Game = null,

    pub fn jsonPtr(self: Ctx, comptime T: type, p: *const T) Error!jsonsave.PtrId {
        if (T == types.ObjectType) return .{ .name = p.odf };
        if (T == aip.Plan) {
            const g = self.game orelse return error.BadSave;
            for (&g.plans, 0..) |*plan, i| if (plan == p) return .{ .index = @intCast(i) };
            return error.BadSave;
        }
        if (T == bzn.Path) {
            const g = self.game orelse return error.BadSave;
            for (g.paths, 0..) |*path, i| if (path == p) return .{ .index = @intCast(i) };
            return error.BadSave;
        }
        if (T == rules.Var or T == rules.Rule or T == rules.Script) return .{ .index = try self.guestAddress(p) };
        @compileError("cannot save a pointer to " ++ @typeName(T));
    }

    pub fn jsonFromPtr(self: Ctx, comptime T: type, id: jsonsave.PtrId) Error!*const T {
        if (T == types.ObjectType) {
            if (id != .name) return error.BadSave;
            const table = self.table orelse return error.BadSave;
            return table.get(id.name) catch error.BadSave;
        }
        if (id != .index) return error.BadSave;
        const i = id.index;
        if (T == aip.Plan) {
            const g = self.game orelse return error.BadSave;
            if (i >= g.plans.len) return error.BadSave;
            return &g.plans[i];
        }
        if (T == bzn.Path) {
            const g = self.game orelse return error.BadSave;
            if (i >= g.paths.len) return error.BadSave;
            return &g.paths[i];
        }
        if (T == rules.Var or T == rules.Rule or T == rules.Script) return self.hostPointer(T, i);
        @compileError("cannot load a pointer to " ++ @typeName(T));
    }

    fn guestAddress(self: Ctx, p: anytype) Error!u32 {
        const m = self.machine orelse return error.BadSave;
        const at = @intFromPtr(p);
        const start = @intFromPtr(m.mem.bytes.ptr);
        if (at < start or at >= start + m.mem.bytes.len) return error.BadSave;
        return m.mem.base + @as(u32, @intCast(at - start));
    }

    fn hostPointer(self: Ctx, comptime T: type, addr: u32) Error!*T {
        const m = self.machine orelse return error.BadSave;
        const s = m.mem.slice(addr, @sizeOf(T)) catch return error.BadSave;
        return @ptrCast(@alignCast(s.ptr));
    }
};

const page_size = 4096;

/// The machine as JSON: `pages` (the memory's size in pages), `memory`
/// (the pages that are not all zero, `[index, bytes]`), the CPU and the
/// guest heap's bookkeeping.
pub fn writeMachine(jw: *Stringify, ctx: Ctx, m: *const emu.Machine) Error!void {
    const bytes = m.mem.bytes;
    const pages: u32 = @intCast(bytes.len / page_size);
    try jw.beginObject();
    try jw.objectField("pages");
    try jsonsave.write(jw, ctx, pages);
    try jw.objectField("memory");
    try jw.beginArray();
    for (0..pages) |i| {
        const page = bytes[i * page_size ..][0..page_size];
        if (allZero(page)) continue;
        try jw.beginArray();
        try jsonsave.write(jw, ctx, @as(u32, @intCast(i)));
        try jsonsave.write(jw, ctx, page.*);
        try jw.endArray();
    }
    try jw.endArray();
    const c = &m.cpu;
    try jw.objectField("cpu");
    try jsonsave.write(jw, ctx, .{ c.regs, c.eip, c.flags, c.fs_base, c.steps, c.st, c.top, c.empty, c.fpu_cw, c.fpu_sw });
    try jw.objectField("free");
    try jsonsave.write(jw, ctx, m.free.items);
    try jw.objectField("used");
    try jw.beginArray();
    var it = m.used.iterator();
    while (it.next()) |kv| try jsonsave.write(jw, ctx, .{ kv.key_ptr.*, kv.value_ptr.* });
    try jw.endArray();
    try jw.objectField("rest");
    try jsonsave.write(jw, ctx, .{ m.next_image, m.heap_start, m.tls, m.tls_used, m.last_error });
    try jw.endObject();
}

pub fn readMachine(v: Value, ctx: Ctx, m: *emu.Machine) Error!void {
    if (v != .object) return error.BadSave;
    const o = v.object;
    const bytes = m.mem.bytes;
    var pages: u32 = 0;
    try jsonsave.readInto(o.get("pages") orelse return error.BadSave, ctx, &pages);
    if (pages != bytes.len / page_size) return error.BadSave;
    @memset(bytes, 0);
    const memory = o.get("memory") orelse return error.BadSave;
    if (memory != .array) return error.BadSave;
    for (memory.array.items) |entry| {
        var page: struct { u32, [page_size]u8 } = undefined;
        try jsonsave.readInto(entry, ctx, &page);
        if (page[0] >= pages) return error.BadSave;
        @memcpy(bytes[page[0] * page_size ..][0..page_size], &page[1]);
    }
    const c = &m.cpu;
    var cpu: struct { [8]u32, u32, u32, u32, u64, [8]f64, u3, u8, u16, u16 } = undefined;
    try jsonsave.readInto(o.get("cpu") orelse return error.BadSave, ctx, &cpu);
    c.regs, c.eip, c.flags, c.fs_base, c.steps, c.st, c.top, c.empty, c.fpu_cw, c.fpu_sw = cpu;
    var free: []const @TypeOf(m.free.items[0]) = &.{};
    try jsonsave.readInto(o.get("free") orelse return error.BadSave, ctx, &free);
    m.free.clearRetainingCapacity();
    try m.free.appendSlice(m.gpa, free);
    var used: []const struct { u32, u32 } = &.{};
    try jsonsave.readInto(o.get("used") orelse return error.BadSave, ctx, &used);
    m.used.clearRetainingCapacity();
    for (used) |kv| try m.used.put(m.gpa, kv[0], kv[1]);
    var rest: struct { u32, u32, [64]u32, u64, u32 } = undefined;
    try jsonsave.readInto(o.get("rest") orelse return error.BadSave, ctx, &rest);
    m.next_image, m.heap_start, m.tls, m.tls_used, m.last_error = rest;
}

fn allZero(s: []const u8) bool {
    for (s) |b| if (b != 0) return false;
    return true;
}

/// writeMission as JSON fields of the object being written: `world`,
/// `machine`, `script` (the host's state) and `game`.
pub fn writeMission(jw: *Stringify, ctx: Ctx, world: *const sim.World, mission: *const host.Mission, g: *const game_mod.Game) Error!void {
    try jw.objectField("world");
    try jsonsave.write(jw, ctx, world.*);
    try jw.objectField("machine");
    try writeMachine(jw, ctx, mission.machine);
    try jw.objectField("script");
    try jsonsave.write(jw, ctx, mission.state.*);
    try jw.objectField("game");
    try jsonsave.write(jw, ctx, g.*);
}

/// Reads what writeMission wrote from the object `v`.
pub fn readMission(v: Value, ctx: Ctx, world: *sim.World, mission: *host.Mission, g: *game_mod.Game) Error!void {
    if (v != .object) return error.BadSave;
    try jsonsave.readInto(v.object.get("world") orelse return error.BadSave, ctx, world);
    try readMachine(v.object.get("machine") orelse return error.BadSave, ctx, mission.machine);
    try jsonsave.readInto(v.object.get("script") orelse return error.BadSave, ctx, mission.state);
    try jsonsave.readInto(v.object.get("game") orelse return error.BadSave, ctx, g);
}

test {
    // Instantiate the writers over every saved type.
    const S = struct {
        fn all(w: *std.Io.Writer, ctx: Ctx, world: *sim.World, mission: *host.Mission, g: *game_mod.Game) !void {
            var jw: Stringify = .{ .writer = w };
            try writeMission(&jw, ctx, world, mission, g);
            try readMission(.null, ctx, world, mission, g);
        }
    };
    _ = &S.all;
}
