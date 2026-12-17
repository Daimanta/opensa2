//! The rule engine the mission DLLs drive: rule variables (`hot_int`,
//! `hot_float`, `dirty_int`, `timer_int`) and rules (a condition and an
//! action function), re-evaluated each frame when a variable they depend
//! on has changed. Behaviour follows the original game's engine
//! (docs/re/mission-scripts.md, "Rule engine"):
//!
//! 1. Running timers count down; one reaching zero is set to 1.
//! 2. Every dirty variable puts the rules that depend on it on the
//!    affected list, then is cleaned (a `dirty_int` never is: rules on it
//!    are evaluated every frame; a fired timer reads 1, then 2, then 0).
//! 3. Each affected rule's condition is evaluated; a rule whose result
//!    changed joins (non-zero) or leaves (zero) the satisfied list.
//! 4. The actions of all satisfied rules fire — every frame until their
//!    condition turns false (the world character's mode; the other mode
//!    fires one at random).
//! 5. Every script (a sequence of step functions) runs its next step,
//!    unless something holds it (an audio message playing, a fade); a
//!    script past its last step is deleted.
//!
//! The game's lists insert at the front and are walked front to back, so
//! the most recently added entry comes first: rules fire newest-satisfied
//! first, dependent rules are collected newest first. We keep that order.
//!
//! Variables and rules are handed to the DLLs as pointers, so their memory
//! keeps the game's layout where the scripts could look: the vtable
//! pointer first, the dirty flag at 4, the value at 0x20 and a timer's
//! remaining seconds at 0x24.

const std = @import("std");
const Allocator = std.mem.Allocator;
const space = @import("space.zig");

pub const Kind = enum(u32) { hot_int, hot_float, dirty_int, timer_int };

pub const Var = extern struct {
    vtable: u32 = 0,
    dirty: u16 = 0,
    _pad: u16 = 0,
    /// The game keeps the dependent-rule list here; ours is in `Engine`.
    _list: [6]u32 = @splat(0),
    /// `i32` or the bits of an `f32` (`hot_float`).
    value: u32,
    /// Seconds left (`timer_int`).
    remaining: f32 = 0,
    kind: Kind,
    index: u32,

    pub fn int(self: *const Var) i32 {
        return @bitCast(self.value);
    }
    pub fn float(self: *const Var) f32 {
        return @bitCast(self.value);
    }
};

comptime {
    std.debug.assert(@offsetOf(Var, "dirty") == 4);
    std.debug.assert(@offsetOf(Var, "value") == 0x20);
    std.debug.assert(@offsetOf(Var, "remaining") == 0x24);
}

pub const Rule = extern struct {
    character: u32 = 0,
    in_affected: u32 = 0,
    last: i32 = 0,
    _0c: u32 = 0,
    /// Function addresses in the DLL (`int cond()` / `void act()`, or
    /// with a `character &` argument when `with_character`).
    condition: u32,
    action: u32,
    with_character: u32,
    name: [100]u8 = @splat(0),
    /// Ours: how often the action fired.
    fires: u32 = 0,

    pub fn nameSlice(self: *const Rule) []const u8 {
        return std.mem.sliceTo(&self.name, 0);
    }
};

comptime {
    std.debug.assert(@offsetOf(Rule, "condition") == 0x10);
    std.debug.assert(@offsetOf(Rule, "name") == 0x1c);
}

/// Calls into the DLL (or, in tests, into Zig).
pub const Calls = struct {
    ctx: ?*anyopaque = null,
    condition: *const fn (?*anyopaque, *Rule) i32,
    action: *const fn (?*anyopaque, *Rule) void,
    /// Runs step function `step` of `script`.
    step: *const fn (?*anyopaque, *Script, u32) void = noStep,

    fn noStep(_: ?*anyopaque, _: *Script, _: u32) void {}
};

/// A step sequence (`character::new_script`); the DLL adds step functions
/// (`int step(script *)`) and may read the fields the game has here.
pub const Script = extern struct {
    vtable: u32 = 0,
    name: [0x78]u8 = @splat(0),
    /// Steps run so far.
    current: u32 = 0,
    /// Non-zero: waiting (for an audio message, a fade, ...).
    hold: i32 = 0,
    _list: [5]u32 = @splat(0),

    pub fn nameSlice(self: *const Script) []const u8 {
        return std.mem.sliceTo(&self.name, 0);
    }
};

comptime {
    std.debug.assert(@offsetOf(Script, "current") == 0x7c);
    std.debug.assert(@offsetOf(Script, "hold") == 0x80);
    std.debug.assert(@sizeOf(Script) == 0x98);
}

const ScriptEntry = struct {
    script: *Script,
    steps: std.ArrayList(u32) = .empty,
};

/// Timers count as stopped/expired below this (the game's constant).
const timer_epsilon: f32 = 0.001;

pub const Engine = struct {
    /// Saved games: the host's callbacks are set up again on load.
    pub const serial_skip = .{"calls"};

    gpa: Allocator,
    /// Where variables, rules and scripts live: memory the DLLs can read
    /// (the interpreter's guest block when a mission runs).
    objects: Allocator,
    calls: Calls,
    /// Vtable addresses to put in new variables, by kind.
    vtables: [4]u32 = @splat(0),
    /// Fire every satisfied rule each frame (else one at random).
    fire_all: bool = true,
    rng: u32 = 0x2545f491,
    vars: std.ArrayList(?*Var) = .empty,
    deps: std.ArrayList(std.ArrayList(*Rule)) = .empty,
    rules: std.ArrayList(*Rule) = .empty,
    dirty: std.ArrayList(*Var) = .empty,
    timers: std.ArrayList(*Var) = .empty,
    affected: std.ArrayList(*Rule) = .empty,
    satisfied: std.ArrayList(*Rule) = .empty,
    scratch: std.ArrayList(*Var) = .empty,
    /// Oldest first (they run oldest first).
    scripts: std.ArrayList(ScriptEntry) = .empty,
    /// Vtable address for new scripts.
    script_vtable: u32 = 0,
    /// Seconds of mission time run so far.
    time: f64 = 0,

    pub fn init(gpa: Allocator, calls: Calls) Engine {
        return .{ .gpa = gpa, .objects = space.allocator(gpa), .calls = calls };
    }

    pub fn deinit(self: *Engine) void {
        for (self.vars.items) |v| if (v) |p| self.objects.destroy(p);
        for (self.deps.items) |*d| d.deinit(self.gpa);
        for (self.rules.items) |r| self.objects.destroy(r);
        for (self.scripts.items) |*sc| {
            sc.steps.deinit(self.gpa);
            self.objects.destroy(sc.script);
        }
        self.scripts.deinit(self.gpa);
        inline for (.{ &self.vars, &self.deps, &self.rules, &self.dirty, &self.timers, &self.affected, &self.satisfied, &self.scratch }) |l| l.deinit(self.gpa);
    }

    // Variables.

    pub fn createVar(self: *Engine, kind: Kind) Allocator.Error!*Var {
        const v = try self.objects.create(Var);
        errdefer self.objects.destroy(v);
        v.* = .{
            .vtable = self.vtables[@backingInt(kind)],
            .value = switch (kind) {
                .hot_float => @bitCast(@as(f32, -1)),
                .timer_int => 0,
                .hot_int, .dirty_int => @bitCast(@as(i32, -1)),
            },
            .kind = kind,
            .index = @intCast(self.vars.items.len),
        };
        try self.vars.append(self.gpa, v);
        try self.deps.append(self.gpa, .empty);
        if (kind == .dirty_int) {
            v.dirty = 1;
            try self.dirty.insert(self.gpa, 0, v);
        }
        return v;
    }

    pub fn destroyVar(self: *Engine, v: *Var) void {
        removeItem(*Var, &self.dirty, v);
        removeItem(*Var, &self.timers, v);
        self.deps.items[v.index].deinit(self.gpa);
        self.deps.items[v.index] = .empty;
        self.vars.items[v.index] = null;
        self.objects.destroy(v);
    }

    /// The `Var` at `addr`, if it is one of ours.
    pub fn varAt(self: *const Engine, addr: usize) ?*Var {
        if (addr == 0) return null;
        // Check through our table rather than trusting the memory.
        for (self.vars.items) |p| if (p) |v| if (space.addr(v) == addr) return v;
        return null;
    }

    pub fn isDirty(v: *const Var) bool {
        return v.kind == .dirty_int or v.dirty != 0;
    }

    pub fn markDirty(v: *Var) void {
        v.dirty = 1;
    }

    pub fn setClean(v: *Var) void {
        switch (v.kind) {
            .dirty_int => {},
            .timer_int => switch (v.int()) {
                0 => v.dirty = 0,
                1 => v.value = 2,
                else => v.value = 0,
            },
            else => v.dirty = 0,
        }
    }

    fn touched(self: *Engine, v: *Var) void {
        if (isDirty(v)) return;
        markDirty(v);
        self.dirty.insert(self.gpa, 0, v) catch {};
    }

    pub fn setInt(self: *Engine, v: *Var, x: i32) void {
        if (v.int() == x) return;
        v.value = @bitCast(x);
        self.touched(v);
    }

    pub fn setFloat(self: *Engine, v: *Var, x: f32) void {
        if (v.float() == x) return;
        v.value = @bitCast(x);
        self.touched(v);
    }

    pub fn addDependent(self: *Engine, v: *Var, r: *Rule) void {
        self.deps.items[v.index].insert(self.gpa, 0, r) catch {};
    }

    pub fn removeDependent(self: *Engine, v: *Var, r: *Rule) void {
        removeItem(*Rule, &self.deps.items[v.index], r);
    }

    pub fn constructAffected(self: *Engine, v: *const Var) void {
        for (self.deps.items[v.index].items) |r| {
            if (r.in_affected != 0) continue;
            self.affected.insert(self.gpa, 0, r) catch return;
            r.in_affected = 1;
        }
    }

    // Timers.

    pub fn timerStart(self: *Engine, v: *Var, seconds: f32) void {
        if (seconds < timer_epsilon) {
            self.timerStop(v);
            self.setInt(v, 1);
            return;
        }
        if (v.remaining < timer_epsilon and std.mem.indexOfScalar(*Var, self.timers.items, v) == null)
            self.timers.insert(self.gpa, 0, v) catch {};
        v.remaining = seconds;
    }

    pub fn timerStop(self: *Engine, v: *Var) void {
        if (v.remaining > 0) removeItem(*Var, &self.timers, v);
        v.remaining = 0;
    }

    pub fn timerUpdate(self: *Engine, v: *Var, dt: f32) void {
        if (v.remaining < timer_epsilon) return;
        v.remaining -= dt;
        if (v.remaining < timer_epsilon) {
            self.setInt(v, 1);
            removeItem(*Var, &self.timers, v);
        }
    }

    // Rules.

    pub fn createRule(self: *Engine, condition: u32, action: u32, name: []const u8, with_character: bool) Allocator.Error!*Rule {
        const r = try self.objects.create(Rule);
        errdefer self.objects.destroy(r);
        r.* = .{ .condition = condition, .action = action, .with_character = @intFromBool(with_character) };
        const n = @min(name.len, r.name.len - 1);
        @memcpy(r.name[0..n], name[0..n]);
        try self.rules.append(self.gpa, r);
        return r;
    }

    pub fn ruleAt(self: *const Engine, addr: usize) ?*Rule {
        if (addr == 0) return null;
        for (self.rules.items) |r| if (space.addr(r) == addr) return r;
        return null;
    }

    pub fn trashRule(self: *Engine, r: *Rule) void {
        removeItem(*Rule, &self.satisfied, r);
        removeItem(*Rule, &self.affected, r);
        removeItem(*Rule, &self.rules, r);
        for (self.deps.items) |*d| while (std.mem.indexOfScalar(*Rule, d.items, r)) |i| {
            _ = d.orderedRemove(i);
        };
        self.objects.destroy(r);
    }

    pub fn trashRuleNamed(self: *Engine, name: []const u8) void {
        for (self.rules.items) |r| if (std.mem.eql(u8, r.nameSlice(), name)) return self.trashRule(r);
    }

    /// One frame of `dt` seconds.
    pub fn update(self: *Engine, dt: f32) void {
        self.time += dt;
        // 1. Timers (a copy: expiring ones leave the list).
        self.scratch.clearRetainingCapacity();
        self.scratch.appendSlice(self.gpa, self.timers.items) catch return;
        for (self.scratch.items) |t| self.timerUpdate(t, dt);

        // 2. Dirty variables put their rules on the affected list.
        var i: usize = 0;
        while (i < self.dirty.items.len) {
            const v = self.dirty.items[i];
            self.constructAffected(v);
            setClean(v);
            if (isDirty(v)) i += 1 else _ = self.dirty.orderedRemove(i);
        }

        // 3. Evaluate.
        for (self.affected.items) |r| {
            r.in_affected = 0;
            const res = self.calls.condition(self.calls.ctx, r);
            if (res == r.last) continue;
            r.last = res;
            if (res != 0) {
                self.satisfied.insert(self.gpa, 0, r) catch {};
            } else removeItem(*Rule, &self.satisfied, r);
        }

        // 4. Fire. (Actions may trash rules: re-check the list each time.)
        if (self.fire_all) {
            var k: usize = 0;
            while (k < self.satisfied.items.len) : (k += 1) self.fire(self.satisfied.items[k]);
        } else if (self.satisfied.items.len > 0) {
            self.rng ^= self.rng << 13;
            self.rng ^= self.rng >> 17;
            self.rng ^= self.rng << 5;
            self.fire(self.satisfied.items[self.rng % self.satisfied.items.len]);
        }
        self.affected.clearRetainingCapacity();

        // 5. Scripts, oldest first; one step each.
        var k: usize = 0;
        while (k < self.scripts.items.len) {
            const sc = &self.scripts.items[k];
            const s = sc.script;
            if (s.current >= sc.steps.items.len) {
                if (s.hold == 0) {
                    var gone = self.scripts.orderedRemove(k);
                    gone.steps.deinit(self.gpa);
                    self.objects.destroy(gone.script);
                    continue;
                }
            } else if (s.hold == 0) {
                const step = sc.steps.items[s.current];
                self.calls.step(self.calls.ctx, s, step);
                // The step may have created scripts (the list may move).
                self.scripts.items[k].script.current += 1;
            }
            k += 1;
        }
    }

    // Scripts.

    pub fn createScript(self: *Engine, name: []const u8) Allocator.Error!*Script {
        const s = try self.objects.create(Script);
        errdefer self.objects.destroy(s);
        s.* = .{ .vtable = self.script_vtable };
        const n = @min(name.len, s.name.len - 1);
        @memcpy(s.name[0..n], name[0..n]);
        try self.scripts.append(self.gpa, .{ .script = s });
        return s;
    }

    pub fn scriptAt(self: *Engine, addr: usize) ?*ScriptEntry {
        for (self.scripts.items) |*sc| if (space.addr(sc.script) == addr) return sc;
        return null;
    }

    pub fn addStep(self: *Engine, sc: *ScriptEntry, step: u32) void {
        sc.steps.append(self.gpa, step) catch {};
    }

    fn fire(self: *Engine, r: *Rule) void {
        r.fires +%= 1;
        self.calls.action(self.calls.ctx, r);
    }
};

fn removeItem(comptime T: type, list: *std.ArrayList(T), item: T) void {
    if (std.mem.indexOfScalar(T, list.items, item)) |i| _ = list.orderedRemove(i);
}

// Tests: conditions and actions are Zig functions picked by `condition`.

const Test = struct {
    engine: *Engine = undefined,
    counter: *Var = undefined,
    timer: *Var = undefined,
    log: std.ArrayList(u8) = .empty,

    fn cond(ctx: ?*anyopaque, r: *Rule) i32 {
        const t: *Test = @ptrCast(@alignCast(ctx.?));
        return switch (r.condition) {
            1 => @intFromBool(t.counter.int() >= 3),
            2 => @intFromBool(t.timer.int() != 0),
            3 => 1,
            else => 0,
        };
    }
    fn act(ctx: ?*anyopaque, r: *Rule) void {
        const t: *Test = @ptrCast(@alignCast(ctx.?));
        t.log.append(std.testing.allocator, @intCast('0' + r.action)) catch {};
        switch (r.action) {
            // Fires once: changes what its condition looks at.
            1 => t.engine.setInt(t.counter, 0),
            2 => {},
            // Counts up each frame it fires.
            3 => t.engine.setInt(t.counter, t.counter.int() + 1),
            else => {},
        }
    }
};

test "rules fire when their variables change" {
    const gpa = std.testing.allocator;
    var t: Test = .{};
    defer t.log.deinit(gpa);
    var e: Engine = .init(gpa, .{ .ctx = &t, .condition = Test.cond, .action = Test.act });
    defer e.deinit();
    t.engine = &e;
    t.counter = try e.createVar(.hot_int);
    t.timer = try e.createVar(.timer_int);
    const always = try e.createVar(.dirty_int);
    try std.testing.expectEqual(@as(i32, -1), t.counter.int());

    const r1 = try e.createRule(1, 1, "reset at three", false);
    e.addDependent(t.counter, r1);
    const r3 = try e.createRule(3, 3, "count", false);
    e.addDependent(always, r3);
    const r2 = try e.createRule(2, 2, "timer", false);
    e.addDependent(t.timer, r2);
    e.setInt(t.counter, 0);
    e.timerStart(t.timer, 0.25);

    for (0..6) |_| e.update(0.1);
    // `count` is satisfied from the first frame and fires every frame.
    // The timer expires in frame 3; cleaning turns its 1 into 2 before
    // conditions run, so `timer` sees 2 and fires (newest satisfied, so
    // before `count`), then 0 in frame 4. The counter reaches 3 in frame
    // 3; `reset` is satisfied in frame 4, fires first and sets it back to
    // 0, which unsatisfies it in frame 5.
    try std.testing.expectEqualStrings("33231333", t.log.items);
    try std.testing.expectEqual(@as(u32, 1), r2.fires);
    try std.testing.expectEqual(@as(usize, 0), e.timers.items.len);
}

test "timer values after expiry" {
    const gpa = std.testing.allocator;
    var t: Test = .{};
    defer t.log.deinit(gpa);
    var e: Engine = .init(gpa, .{ .ctx = &t, .condition = Test.cond, .action = Test.act });
    defer e.deinit();
    const v = try e.createVar(.timer_int);
    e.timerStart(v, 0.15);
    e.update(0.1);
    try std.testing.expectEqual(@as(i32, 0), v.int());
    e.update(0.1);
    // Expired this frame, then cleaned once: 1 -> 2.
    try std.testing.expectEqual(@as(i32, 2), v.int());
    e.update(0.1);
    try std.testing.expectEqual(@as(i32, 0), v.int());
    // Still dirty for one more frame (its rules see the 0).
    try std.testing.expect(Engine.isDirty(v));
    e.update(0.1);
    try std.testing.expect(!Engine.isDirty(v));
    e.timerStart(v, 0);
    try std.testing.expectEqual(@as(i32, 1), v.int());
}

const StepTest = struct {
    log: std.ArrayList(u8) = .empty,
    fn step(ctx: ?*anyopaque, s: *Script, f: u32) void {
        const t: *StepTest = @ptrCast(@alignCast(ctx.?));
        t.log.append(std.testing.allocator, @intCast(f)) catch {};
        // Step 'b' waits for something.
        if (f == 'b') s.hold += 1;
    }
    fn never(_: ?*anyopaque, _: *Rule) i32 {
        return 0;
    }
    fn nothing(_: ?*anyopaque, _: *Rule) void {}
};

test "scripts run one step per frame and wait while held" {
    const gpa = std.testing.allocator;
    var t: StepTest = .{};
    defer t.log.deinit(gpa);
    var e: Engine = .init(gpa, .{ .ctx = &t, .condition = StepTest.never, .action = StepTest.nothing, .step = StepTest.step });
    defer e.deinit();
    const s = try e.createScript("intro");
    for ("abc") |c| e.addStep(e.scriptAt(space.addr(s)).?, c);
    e.update(0.1);
    e.update(0.1);
    try std.testing.expectEqualStrings("ab", t.log.items);
    e.update(0.1);
    try std.testing.expectEqualStrings("ab", t.log.items);
    s.hold -= 1;
    e.update(0.1);
    try std.testing.expectEqualStrings("abc", t.log.items);
    try std.testing.expectEqual(@as(usize, 1), e.scripts.items.len);
    // Past its last step: deleted.
    e.update(0.1);
    try std.testing.expectEqual(@as(usize, 0), e.scripts.items.len);
}
