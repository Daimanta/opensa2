//! Loads a mission's two DLLs (`<map>S.dsl` script, `<map>R.drl` rules)
//! into the x86 interpreter (`emu.zig`), on any host: KERNEL32 imports go
//! to its stand-ins, the rules DLL's imports of the script DLL are bound
//! to the script image, and each DLL's entry point (DllMain, which
//! initialises its statically linked C runtime) runs.

const std = @import("std");
const files = @import("../files.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const loader = @import("loader.zig");
const interface = @import("interface.zig");
const rule_engine = @import("rules.zig");
const game = @import("game.zig");
const emu = @import("emu.zig");
const space = @import("space.zig");
const economy = @import("../sim/economy.zig");
const sim_types = @import("../sim/types.zig");

/// Mission code can run in this build (always: it is interpreted).
pub const supported = true;

pub const Error = error{ MissionNotFound, UnsupportedHost, OutOfExecutableMemory, DllInitFailed, MissingKernel32, MissingScriptEntry, InterfaceVersion } || loader.Error || interface.LayoutError || Io.Dir.ReadFileAllocError || emu.Error;

/// Reads `<stem>S.dsl` and `<stem>R.drl` (case-insensitively).
fn readPair(arena: Allocator, io: Io, dir: Io.Dir, stem: []const u8) Error!struct { script: []const u8, rules: ?[]const u8 } {
    var script: ?[]const u8 = null;
    var rules: ?[]const u8 = null;
    var it = dir.iterate();
    while (it.next(io) catch return error.MissionNotFound) |entry| {
        const n = entry.name;
        if (n.len != stem.len + 5 or !std.ascii.startsWithIgnoreCase(n, stem)) continue;
        const tail = n[stem.len..];
        const limit: Io.Limit = .limited(64 * 1024 * 1024);
        if (std.ascii.eqlIgnoreCase(tail, "S.dsl")) script = try dir.readFileAlloc(io, n, arena, limit);
        if (std.ascii.eqlIgnoreCase(tail, "R.drl")) rules = try dir.readFileAlloc(io, n, arena, limit);
    }
    return .{ .script = script orelse return error.MissionNotFound, .rules = rules };
}

/// The map file (in bzn/) a mission plays on: `<mission>.bzn` if there is
/// one, else the map whose header names the mission's rules DLL
/// (a2_tutorial1 plays on a2_tutorial_UI.bzn).
pub fn missionMap(arena: Allocator, io: Io, bzn_dir: Io.Dir, stem: []const u8) ![]const u8 {
    var it = bzn_dir.iterate();
    while (try it.next(io)) |entry| {
        const n = entry.name;
        if (n.len == stem.len + 4 and std.ascii.startsWithIgnoreCase(n, stem) and std.ascii.endsWithIgnoreCase(n, ".bzn")) return arena.dupe(u8, n);
    }
    const rules = try std.fmt.allocPrint(arena, "{s}r.drl", .{stem});
    it = bzn_dir.iterate();
    var head: [4096]u8 = undefined;
    while (try it.next(io)) |entry| {
        if (!std.ascii.endsWithIgnoreCase(entry.name, ".bzn")) continue;
        var file = bzn_dir.openFile(io, entry.name, .{}) catch continue;
        defer file.close(io);
        const len = file.readPositionalAll(io, &head, 0) catch continue;
        if (std.ascii.findIgnoreCase(head[0..len], rules) != null) return arena.dupe(u8, entry.name);
    }
    return error.MissionNotFound;
}

pub const Report = struct {
    script: loader.Image,
    rules: ?loader.Image,
    kernel32_imports: usize,
    sibling_imports: usize,
};

/// Maps both DLLs into ordinary memory (any host) to check that every
/// import is either a KERNEL32 function or an export of the sibling DLL.
pub fn check(arena: Allocator, io: Io, dir: Io.Dir, stem: []const u8) Error!Report {
    const pair = try readPair(arena, io, dir, stem);
    const Ctx = struct {
        sibling: ?*const loader.Image = null,
        kernel32: usize = 0,
        siblings: usize = 0,
        fn resolve(ptr: *anyopaque, dll: []const u8, name: ?[]const u8, _: u16) ?u32 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (std.ascii.eqlIgnoreCase(dll, "KERNEL32.dll")) {
                self.kernel32 += 1;
                return 0x7700_0000;
            }
            if (loader.isMissionDll(dll)) if (self.sibling) |s| {
                const a = loader.siblingExport(s, dll, name) orelse return null;
                self.siblings += 1;
                return a;
            };
            return null;
        }
    };
    var ctx: Ctx = .{};
    const r: loader.Resolver = .{ .context = &ctx, .resolve = Ctx.resolve };
    const script_pe = try @import("../formats/pe.zig").parse(arena, pair.script);
    const script_mem = try arena.alloc(u8, script_pe.size_of_image);
    const script = try loader.mapImage(arena, pair.script, script_mem, script_pe.image_base, r, true);
    var rules: ?loader.Image = null;
    if (pair.rules) |rb| {
        ctx.sibling = &script;
        const rp = try @import("../formats/pe.zig").parse(arena, rb);
        const mem = try arena.alloc(u8, rp.size_of_image);
        // Load the rules DLL somewhere else, as the OS would if its
        // preferred base were taken, to exercise relocation.
        rules = try loader.mapImage(arena, rb, mem, rp.image_base +% 0x0100_0000, r, true);
    }
    return .{ .script = script, .rules = rules, .kernel32_imports = ctx.kernel32, .sibling_imports = ctx.siblings };
}

/// A mission's DLLs loaded and initialised (32-bit Windows only).
///
/// Order, as the scripts expect: the script DLL is loaded and its C
/// runtime initialised, then `ScriptExtendInterface(g_pSI, 0x33)` hands it
/// the interface object (it stores it in its exported `g_pSI`), and only
/// then the rules DLL, whose global constructors already call `g_pSI`.
pub const Mission = struct {
    machine: *emu.Machine,
    script: loader.Image,
    rules: ?loader.Image,
    slots: []const interface.Slot,
    /// Calls per interface slot so far.
    calls: []u32,
    impl: *interface.Impl,
    state: *State,

    /// Loads and initialises `<stem>S.dsl` and `<stem>R.drl` from
    /// `dir` (the install's missions folder); the interface layout comes
    /// from the install's Armada2.exe and armada2.map.
    pub fn load(arena: Allocator, io: Io, install_dir: Io.Dir, dir: Io.Dir, stem: []const u8) Error!Mission {
        const exe = try install_dir.readFileAlloc(io, "Armada2.exe", arena, .limited(64 * 1024 * 1024));
        const map_text = files.read(io, install_dir, arena, "armada2.map", .limited(64 * 1024 * 1024)) catch return error.MissionNotFound;
        const lay = try interface.layout(arena, exe, map_text);
        const slots = lay.slots;
        const calls = try arena.alloc(u32, slots.len);
        @memset(calls, 0);
        const impl = try arena.create(interface.Impl);
        const vts = try arena.alloc(u32, lay.classes.len);
        @memset(vts, 0);
        const state = try arena.create(State);
        impl.* = .{ .slots = slots, .classes = lay.classes, .vtables = vts, .calls = calls, .handler = State.handle, .ctx = state };

        const m = try emu.Machine.init(std.heap.page_allocator, emu.default_size);
        errdefer m.deinit();
        space.machine = m;
        errdefer space.machine = null;

        const pair = try readPair(arena, io, dir, stem);
        const script = try m.loadImage(arena, "script", pair.script, null);
        var rules: ?*emu.Machine.Loaded = null;
        const Sib = struct {
            img: *const loader.Image,
            fn resolve(ptr: *anyopaque, dll: []const u8, name: ?[]const u8, _: u16) ?u32 {
                const c: *@This() = @ptrCast(@alignCast(ptr));
                if (!loader.isMissionDll(dll)) return null;
                return loader.siblingExport(c.img, dll, name);
            }
        };
        var sib: Sib = .{ .img = &script.image };
        // Images first (the heap starts after them), then the interface.
        if (pair.rules) |rb| rules = try m.loadImage(arena, "rules", rb, .{ .context = &sib, .resolve = Sib.resolve });
        const g_psi = try interface.build(arena, m, impl);
        try state.init(arena, impl);

        if (try m.attach(script) == 0) return error.DllInitFailed;
        const extend = script.image.exportAddress("ScriptExtendInterface") orelse return error.MissingScriptEntry;
        if (try m.call(extend, &.{ g_psi, interface.version }, null) != interface.version) return error.InterfaceVersion;
        if (rules) |r| if (try m.attach(r) == 0) return error.DllInitFailed;
        return .{ .machine = m, .script = script.image, .rules = if (rules) |r| r.image else null, .slots = slots, .calls = calls, .impl = impl, .state = state };
    }

    /// Runs the script's `ScriptInit()` (sets up its rules and variables).
    pub fn init(self: *Mission) Error!void {
        const f = self.script.exportAddress("ScriptInit") orelse return error.MissingScriptEntry;
        _ = try self.machine.call(f, &.{}, null);
    }

    /// Runs the rule engine for one frame of `dt` seconds.
    pub fn update(self: *Mission, dt: f32) void {
        self.state.upkeep(dt);
        self.state.engine.update(dt);
    }

    /// The player skips the cutscene (the game's isCineractiveCancel).
    pub fn cancelCineractive(self: *Mission) void {
        if (self.state.global("isCineractiveCancel")) |v| self.state.engine.setInt(v, 1);
        // Cineractive::Update lets the waiting script go on a cancel.
        State.release(self.state.cine_wait);
        self.state.cine_wait = null;
    }

    /// The player pressed Enter (`WaitForEnterKey`).
    pub fn pressEnter(self: *Mission) void {
        if (self.state.game) |g| g.presentation.waiting_for_enter = false;
    }

    /// Lets the interface methods act on `g`'s world (before `init`).
    pub fn attachGame(self: *Mission, g: *game.Game) void {
        self.state.game = g;
    }

    pub fn engine(self: *Mission) *rule_engine.Engine {
        return &self.state.engine;
    }

    pub fn unload(self: *Mission) void {
        if (space.machine == self.machine) space.machine = null;
        self.machine.deinit();
    }

    /// Address of an export of the script (else the rules) DLL.
    pub fn exportAddress(self: *const Mission, name: []const u8) ?u32 {
        if (self.script.exportAddress(name)) |a| return a;
        if (self.rules) |*r| return r.exportAddress(name);
        return null;
    }
};

/// The host side of the interface: the rule engine and the game objects
/// the scripts hold (the world character, its rule engine, the game's
/// global rule variables). Methods not implemented yet return 0; the
/// first call of each method is logged.
pub const State = struct {
    /// Saved games: the interface, the game link and the vector ring are
    /// set up again on load (the ring's contents are in guest memory).
    pub const serial_skip = .{ "impl", "unhandled", "game", "vectors", "trace_from", "log_rules", "log_calls" };

    arena: Allocator,
    impl: *interface.Impl,
    engine: rule_engine.Engine,
    /// The `character` the rules belong to (`ScriptGet_WORLD`).
    world: u32,
    /// Its rule engine (`character::GetIIIE`).
    iiie: u32,
    /// `ScriptGet_*` results, by slot (the game hands out its globals).
    globals: []u32,
    /// Calls per slot that nothing handled (they returned 0).
    unhandled: []u32,
    /// From this mission time on, print every interface call.
    trace_from: ?f64 = null,
    /// Print each rule's first firing.
    log_rules: bool = true,
    /// Print the first call of each interface method.
    log_calls: bool = true,
    /// The world the interface methods act on, once attached.
    game: ?*game.Game = null,
    /// Vectors handed out by reference (`const Vector3 &GetLocation`);
    /// a ring, as scripts read them right after the call.
    vectors: *[64][3]f32 = undefined,
    next_vector: usize = 0,
    /// Frames run (the game's AI statistics run every 200).
    frame: u64 = 0,
    /// Seconds until the current cutscene shot counts as done.
    shot_left: f32 = 0,
    /// Audio messages playing: each holds the script that started it.
    messages: std.ArrayList(Message) = .empty,
    /// Script waiting for the Enter key.
    enter_wait: ?*rule_engine.Script = null,
    /// Script waiting for the current fade (FadeIn/FadeOut).
    fade_wait: ?*rule_engine.Script = null,
    /// Script waiting for the current cineractive to end.
    cine_wait: ?*rule_engine.Script = null,
    /// The cinematic movie playing in the portrait view (PlayCinematicMovie;
    /// CinematicView::StartVideo 0x4e61f0): seconds left, and the script
    /// it holds until it ends (StopVideo releases it).
    movie_left: f32 = 0,
    movie_wait: ?*rule_engine.Script = null,

    const Message = struct { id: i32, left: f32, script: ?*rule_engine.Script };

    fn init(self: *State, arena: Allocator, impl: *interface.Impl) !void {
        self.* = .{
            .arena = arena,
            .impl = impl,
            .engine = .init(arena, .{ .ctx = self, .condition = condition, .action = action, .step = step }),
            .world = try self.object("character"),
            .iiie = try self.object("IIIE"),
            .globals = try arena.alloc(u32, impl.slots.len),
            .unhandled = try arena.alloc(u32, impl.slots.len),
        };
        @memset(self.globals, 0);
        @memset(self.unhandled, 0);
        self.vectors = try space.allocator(arena).create([64][3]f32);
        inline for (.{ "hot_int", "hot_float", "dirty_int", "timer_int" }, 0..) |n, k|
            self.engine.vtables[k] = self.vtableOf(n);
        self.engine.script_vtable = self.vtableOf("script");
    }

    fn vtableOf(self: *const State, class: []const u8) u32 {
        for (self.impl.classes, 0..) |c, i| if (std.mem.eql(u8, c.name, class)) return self.impl.vtables[i];
        return 0;
    }

    /// A zeroed object of `class` (its vtable pointer first).
    fn object(self: *State, class: []const u8) !u32 {
        const m = space.machine orelse return error.OutOfMemory;
        const a = try m.alloc(256, 16);
        try m.mem.write(u32, a, self.vtableOf(class));
        return a;
    }

    fn kindOf(class: []const u8) ?rule_engine.Kind {
        return std.meta.stringToEnum(rule_engine.Kind, class);
    }

    fn handle(ctx: ?*anyopaque, slot: u32, this: u32, args: [*]const u32) u32 {
        const self: *State = @ptrCast(@alignCast(ctx.?));
        const r = self.handleCall(slot, this, args);
        if (self.trace_from) |t| if (self.engine.time >= t) std.debug.print("      -> 0x{x}\n", .{r});
        return r;
    }

    fn handleCall(self: *State, slot: u32, this: u32, args: [*]const u32) u32 {
        const s = self.impl.slots[slot];
        const class = self.impl.classes[s.class].name;
        if (self.log_calls and self.impl.calls[slot] == 1) std.debug.print("  script calls {s}::{s} (slot {d})\n", .{ class, s.name, slot });
        if (self.trace_from) |t| if (self.engine.time >= t) {
            const n = @min(s.arg_bytes / 4, 6);
            std.debug.print("  [{d:.1}s] {s}::{s}(", .{ self.engine.time, class, s.name });
            for (0..n) |k| std.debug.print("{s}0x{x}", .{ if (k > 0) ", " else "", args[k] });
            std.debug.print(")\n", .{});
        };
        const eql = std.mem.eql;
        if (eql(u8, class, "ScriptInterfaceImp")) return self.interfaceCall(slot, s, args);
        if (eql(u8, class, "character")) {
            if (eql(u8, s.name, "GetIIIE")) return self.iiie;
            if (eql(u8, s.name, "new_script")) {
                const name = space.cstr(args[0]);
                const sc = self.engine.createScript(name) catch return 0;
                return space.addr(sc);
            }
            return 0;
        }
        if (eql(u8, class, "script")) {
            if (eql(u8, s.name, "add_step")) if (self.engine.scriptAt(this)) |sc| self.engine.addStep(sc, args[0]);
            return 0;
        }
        if (eql(u8, class, "IIIE")) {
            if (eql(u8, s.name, "create_rule")) {
                const name = space.cstr(args[2]);
                const with_character = std.mem.indexOf(u8, s.symbol, "character") != null;
                const r = self.engine.createRule(args[0], args[1], name, with_character) catch return 0;
                return space.addr(r);
            }
            if (eql(u8, s.name, "trash_rule")) {
                if (std.mem.indexOf(u8, s.symbol, "PAVrule") != null) {
                    if (self.engine.ruleAt(args[0])) |r| self.engine.trashRule(r);
                } else self.engine.trashRuleNamed(space.cstr(args[0]));
            }
            return 0;
        }
        if (std.mem.endsWith(u8, class, "Fleet")) {
            const g = self.game orelse return 0;
            return g.fleetCall(this, s.name, args) orelse 0;
        }
        const v = self.engine.varAt(this) orelse return 0;
        return self.varCall(v, s.name, args);
    }

    fn varCall(self: *State, v: *rule_engine.Var, m: []const u8, args: [*]const u32) u32 {
        const e = &self.engine;
        const eql = std.mem.eql;
        if (std.mem.startsWith(u8, m, "?_G") or std.mem.startsWith(u8, m, "?_E")) {
            const addr: u32 = space.addr(v);
            e.destroyVar(v);
            return addr;
        }
        if (eql(u8, m, "add_dependent_rule")) {
            if (e.ruleAt(args[0])) |r| e.addDependent(v, r);
        } else if (eql(u8, m, "remove_dependent_rule")) {
            if (e.ruleAt(args[0])) |r| e.removeDependent(v, r);
        } else if (eql(u8, m, "construct_affected_rules_lists")) {
            e.constructAffected(v);
        } else if (eql(u8, m, "is_dirty")) {
            return @intFromBool(rule_engine.Engine.isDirty(v));
        } else if (eql(u8, m, "set_clean")) {
            rule_engine.Engine.setClean(v);
        } else if (eql(u8, m, "mark_dirty")) {
            rule_engine.Engine.markDirty(v);
        } else if (std.mem.startsWith(u8, m, "?4")) {
            if (v.kind == .hot_float) e.setFloat(v, @bitCast(args[0])) else e.setInt(v, @bitCast(args[0]));
        } else if (std.mem.startsWith(u8, m, "?B")) {
            return v.value;
        } else if (eql(u8, m, "start")) {
            e.timerStart(v, @bitCast(args[0]));
        } else if (eql(u8, m, "stop")) {
            e.timerStop(v);
        } else if (eql(u8, m, "update")) {
            e.timerUpdate(v, @bitCast(args[0]));
        } else if (eql(u8, m, "time")) {
            return @bitCast(v.remaining);
        }
        return 0;
    }

    fn interfaceCall(self: *State, slot: u32, s: interface.Slot, args: [*]const u32) u32 {
        const m = s.name;
        // Methods returning a Vector3: by value through the hidden result
        // pointer (first argument; return it), or by reference (return a
        // pointer to one of ours). Unknown ones give (0, 0, 0) rather
        // than a null pointer.
        switch (vectorReturn(s.symbol)) {
            .value => {
                const out = space.ptr(*align(1) [3]f32, args[0]);
                out.* = if (self.game) |g| g.vector(m, s.symbol, args + 1) orelse @splat(0) else @splat(0);
                return args[0];
            },
            .reference => {
                const v = &self.vectors[self.next_vector];
                self.next_vector = (self.next_vector + 1) % self.vectors.len;
                v.* = if (self.game) |g| g.vector(m, s.symbol, args) orelse @splat(0) else @splat(0);
                return space.addr(v);
            },
            .none => {},
        }
        // Save-game registration (called at load, before the game is
        // attached): nothing to do until games can be saved.
        if (std.mem.eql(u8, m, "AddToLoad") or std.mem.eql(u8, m, "AddToSave")) return 0;
        if (std.mem.startsWith(u8, m, "CineractiveShot")) {
            if (self.global("isCineractiveDone")) |v| self.engine.setInt(v, 0);
            self.shot_left = shot_seconds;
            if (self.game) |g| {
                _ = g.callOverload(m, s.symbol, args);
                if (g.presentation.shotSeconds()) |secs| {
                    self.shot_left = @max(secs, 0.1);
                }
            }
            return 0;
        }
        if (std.mem.eql(u8, m, "AudioMessage")) {
            // (script, wav, no_wait): plays; unless no_wait the script waits
            // until it is done (AudioOverlay::Play gets the script only
            // then).
            const file = space.cstr(args[1]);
            const g = self.game;
            const id: i32 = if (g) |x| blk: {
                defer x.next_id += 1;
                break :blk x.next_id;
            } else @intCast(self.messages.items.len + 1);
            const secs = if (g) |x| x.soundSeconds(file) orelse shot_seconds else shot_seconds;
            const sc: ?*rule_engine.Script = if (self.engine.scriptAt(args[0])) |e| e.script else null;
            const hold = args[2] & 0xff == 0;
            if (hold) if (sc) |x| {
                x.hold += 1;
            };
            self.messages.append(self.arena, .{ .id = id, .left = secs, .script = if (hold) sc else null }) catch {};
            if (g) |x| x.presentation.sounds.append(x.gpa, .{ .file = file, .id = id }) catch {};
            return @bitCast(id);
        }
        if (std.mem.eql(u8, m, "IsAudioMessageDone") or std.mem.eql(u8, m, "StopAudioMessage")) {
            const id: i32 = @bitCast(args[0]);
            // Stopping cuts the sound off too (the frontend takes the id).
            if (m[0] == 'S') if (self.game) |g| g.presentation.stopped.append(g.gpa, id) catch {};
            for (self.messages.items, 0..) |msg, i| if (msg.id == id) {
                if (m[0] == 'I') return 0;
                release(msg.script);
                _ = self.messages.orderedRemove(i);
                break;
            };
            return 1;
        }
        if (std.mem.eql(u8, m, "CineractiveStart")) {
            // (script, no_wait): unless no_wait the script waits until the
            // current shot is done or the player cancels (the Cineractive
            // keeps it; CineractiveEnd also lets it go).
            if (self.cine_wait) |old| release(old);
            self.cine_wait = null;
            if (args[1] & 0xff == 0) if (self.engine.scriptAt(args[0])) |e| {
                e.script.hold += 1;
                self.cine_wait = e.script;
            };
        }
        if (std.mem.eql(u8, m, "PlayCinematicMovie")) {
            // (script, bink, ?, no_wait): a bink that does not exist is
            // only logged; else it plays in the cinematic view and, unless
            // no_wait, the script's step waits until it ends. Starting one
            // while another plays does nothing (StartVideo checks +0x24).
            if (self.movie_left > 0) return 0;
            const file = space.cstr(args[1]);
            const g = self.game orelse return 0;
            const secs = g.movieSeconds(file) orelse return 0;
            // Game.call keeps the name for the viewer (presentation.movie).
            _ = g.call(m, args);
            if (g.presentation.movie == null) return 0;
            self.movie_left = @max(secs, 0.1);
            if (args[3] & 0xff == 0) if (self.engine.scriptAt(args[0])) |e| {
                e.script.hold += 1;
                self.movie_wait = e.script;
            };
            return 0;
        }
        if (std.mem.eql(u8, m, "StopMovie")) {
            self.stopMovie();
            return 0;
        }
        if (std.mem.eql(u8, m, "IsMoviePlaying")) return @intFromBool(self.movie_left > 0);
        if (std.mem.eql(u8, m, "CineractiveEnd")) {
            if (self.cine_wait) |old| release(old);
            self.cine_wait = null;
        }
        if (std.mem.eql(u8, m, "FadeIn") or std.mem.eql(u8, m, "FadeOut") or std.mem.eql(u8, m, "FadeRemove")) {
            // (script, seconds, delay, colour, no_wait): unless no_wait the
            // script waits until the fade is done. ScreenFade keeps one
            // waiting script (a new fade replaces it).
            if (self.fade_wait) |old| release(old);
            self.fade_wait = null;
            if (m[4] != 'R' and args[4] & 0xff == 0) if (self.engine.scriptAt(args[0])) |e| {
                e.script.hold += 1;
                self.fade_wait = e.script;
            };
            if (self.game == null) if (self.fade_wait) |sc| {
                release(sc);
                self.fade_wait = null;
            };
        }
        if (std.mem.eql(u8, m, "WaitForEnterKey")) {
            const sc = (self.engine.scriptAt(args[0]) orelse return 0).script;
            sc.hold += 1;
            if (self.enter_wait) |old| release(old);
            self.enter_wait = sc;
            if (self.game) |g| g.presentation.waiting_for_enter = true else {
                release(sc);
                self.enter_wait = null;
            }
            return 0;
        }
        if (std.mem.eql(u8, m, "GetTime")) return @bitCast(@as(f32, @floatCast(self.engine.time)));
        if (std.mem.eql(u8, m, "HasTimeElapsed")) return @intFromBool(self.engine.time >= @as(f32, @bitCast(args[0])));
        if (std.mem.startsWith(u8, m, "ScriptCreate_")) {
            const v = self.engine.createVar(kindOf(s.ret_class orelse return 0) orelse return 0) catch return 0;
            return space.addr(v);
        }
        if (std.mem.startsWith(u8, m, "ScriptDestroy_")) {
            if (self.engine.varAt(args[0])) |v| self.engine.destroyVar(v);
            return 0;
        }
        if (std.mem.startsWith(u8, m, "ScriptGet_")) {
            if (self.globals[slot] != 0) return self.globals[slot];
            const class = s.ret_class orelse return 0;
            const addr: u32 = if (std.mem.eql(u8, class, "character"))
                self.world
            else if (kindOf(class)) |k| blk: {
                // The game's globals are built with the class defaults
                // (ALWAYS_EVALUATE keeps -1: rules use it as an
                // always-true gate); the values the game maintains start
                // at 0 (isCineractiveCancel = -1 would read as
                // "cancelled").
                const v = self.engine.createVar(k) catch return 0;
                if (k != .dirty_int) v.value = 0;
                break :blk space.addr(v);
            } else self.object(class) catch 0;
            self.globals[slot] = addr;
            return addr;
        }
        if (self.game) |g| {
            // CreateNew*Fleet: a fleet object the script drives through
            // its virtual methods.
            if (s.ret_class) |class| if (std.mem.endsWith(u8, class, "Fleet")) {
                const addr = self.object(class) catch return 0;
                g.addFleet(addr, class) catch return 0;
                return addr;
            };
            if (g.callOverload(m, s.symbol, args)) |r| return r;
            if (g.call(m, args)) |r| return r;
        }
        self.unhandled[slot] +%= 1;
        return 0;
    }

    /// The game global `ScriptGet_<name>` hands out, if a script asked
    /// for it.
    fn global(self: *State, name: []const u8) ?*rule_engine.Var {
        var buf: [64]u8 = undefined;
        const full = std.fmt.bufPrint(&buf, "ScriptGet_{s}", .{name}) catch return null;
        for (self.impl.slots, 0..) |s, i| if (std.mem.eql(u8, s.name, full)) {
            return self.engine.varAt(self.globals[i]);
        };
        return null;
    }

    fn teamGlobal(self: *State, comptime prefix: []const u8, team: usize) ?*rule_engine.Var {
        var buf: [32]u8 = undefined;
        return self.global(std.fmt.bufPrint(&buf, prefix ++ "{d}", .{team}) catch return null);
    }

    /// Keeps the game's globals current, as the game does:
    /// - strength_team_N: total maxHealth of the team's units (the AI's
    ///   statistics, every 200 frames);
    /// - moons_team_N: moons the team mines (the frame after);
    /// - tried_warp_team_N: 1 once a ship of the team has warped (the game
    ///   sets it on a warp order; our ships pick warp themselves);
    /// - isCineractiveDone: 1 when the current shot's camera move ends
    ///   (no camera yet: a shot lasts `shot_seconds`).
    /// CinematicView::StopVideo (0x4e62e0): the movie ends, the waiting
    /// script goes on.
    fn stopMovie(self: *State) void {
        self.movie_left = 0;
        release(self.movie_wait);
        self.movie_wait = null;
        if (self.game) |g| g.presentation.movie = null;
    }

    fn release(s: ?*rule_engine.Script) void {
        if (s) |sc| sc.hold = @max(sc.hold - 1, 0);
    }

    fn upkeep(self: *State, dt: f32) void {
        defer self.frame += 1;
        var i: usize = 0;
        while (i < self.messages.items.len) {
            const msg = &self.messages.items[i];
            msg.left -= dt;
            if (msg.left <= 0) {
                release(msg.script);
                _ = self.messages.orderedRemove(i);
            } else i += 1;
        }
        if (self.enter_wait) |sc| {
            const waiting = if (self.game) |g| g.presentation.waiting_for_enter else false;
            if (!waiting) {
                release(sc);
                self.enter_wait = null;
            }
        }
        if (self.game) |g| g.presentation.update(dt);
        if (self.movie_left > 0) {
            self.movie_left -= dt;
            if (self.movie_left <= 0) self.stopMovie();
        }
        if (self.fade_wait) |sc| {
            const running = if (self.game) |g| g.presentation.fade_running else false;
            if (!running) {
                release(sc);
                self.fade_wait = null;
            }
        }
        if (self.shot_left > 0) {
            self.shot_left -= dt;
            if (self.shot_left <= 0) {
                if (self.global("isCineractiveDone")) |v| self.engine.setInt(v, 1);
                // Cineractive::Update: once the shot's camera tracks are
                // all done, the script waiting on CineractiveStart goes
                // on (the camera stays until CineractiveEnd).
                release(self.cine_wait);
                self.cine_wait = null;
            }
        }
        const g = self.game orelse return;
        const w = g.world;
        const n = economy.max_teams;
        if (self.frame % 200 == 0) {
            var strength: [n]f32 = @splat(0);
            for (w.entities.items) |*e| {
                if (!e.alive or e.team <= 0 or e.team >= n) continue;
                const t = e.object_type orelse continue;
                if (t.kind == .ship or sim_types.isStation(t.kind)) strength[@intCast(e.team)] += t.max_health;
            }
            for (1..n) |t| if (self.teamGlobal("strength_team_", t)) |v| self.engine.setFloat(v, strength[t]);
        }
        if (self.frame % 200 == 1) {
            var moons: [n]i32 = @splat(0);
            var seen: [n]std.ArrayList(u32) = @splat(.empty);
            defer for (&seen) |*l| l.deinit(self.arena);
            for (w.entities.items) |*e| {
                if (!e.alive or e.team <= 0 or e.team >= n) continue;
                const m = e.moon orelse continue;
                const ti: usize = @intCast(e.team);
                if (std.mem.indexOfScalar(u32, seen[ti].items, m) != null) continue;
                seen[ti].append(self.arena, m) catch continue;
                moons[ti] += 1;
            }
            for (1..n) |t| if (self.teamGlobal("moons_team_", t)) |v| self.engine.setInt(v, moons[t]);
        }
        for (w.entities.items) |*e| {
            if (!e.alive or !e.warping or e.team <= 0 or e.team >= n) continue;
            if (self.teamGlobal("tried_warp_team_", @intCast(e.team))) |v| self.engine.setInt(v, 1);
        }
    }

    /// Seconds a cutscene shot lasts until the camera is animated.
    const shot_seconds: f32 = 3;

    fn condition(ctx: ?*anyopaque, r: *rule_engine.Rule) i32 {
        const self: *State = @ptrCast(@alignCast(ctx.?));
        const m = space.machine orelse return 0;
        const args: []const u32 = if (r.with_character != 0) &.{self.world} else &.{};
        return @bitCast(m.call(r.condition, args, null) catch |err| blk: {
            guestFailed(m, "condition", r.nameSlice(), err);
            break :blk 0;
        });
    }

    fn step(ctx: ?*anyopaque, sc: *rule_engine.Script, f: u32) void {
        _ = ctx;
        const m = space.machine orelse return;
        _ = m.call(f, &.{space.addr(sc)}, null) catch |err| guestFailed(m, "script step", sc.nameSlice(), err);
    }

    fn action(ctx: ?*anyopaque, r: *rule_engine.Rule) void {
        const self: *State = @ptrCast(@alignCast(ctx.?));
        const m = space.machine orelse return;
        if (self.log_rules and r.fires == 1) std.debug.print("  [{d:.1}s] rule {s}\n", .{ self.engine.time, r.nameSlice() });
        const args: []const u32 = if (r.with_character != 0) &.{self.world} else &.{};
        _ = m.call(r.action, args, null) catch |err| guestFailed(m, "action", r.nameSlice(), err);
    }

    fn guestFailed(m: *emu.Machine, what: []const u8, name: []const u8, err: anyerror) void {
        std.debug.print("  mission code failed in {s} {s}: {t} at 0x{x}\n", .{ what, name, err, m.cpu.eip });
    }
};

/// Whether a method (by mangled symbol) returns a Vector3 by value or by
/// reference.
fn vectorReturn(symbol: []const u8) enum { none, value, reference } {
    const at = std.mem.indexOf(u8, symbol, "@@") orelse return .none;
    const rest = symbol[at + 2 ..];
    if (rest.len < 3) return .none;
    const ret = rest[3..];
    if (std.mem.startsWith(u8, ret, "?AVVector3@@")) return .value;
    if (std.mem.startsWith(u8, ret, "ABVVector3@@") or std.mem.startsWith(u8, ret, "AAVVector3@@")) return .reference;
    return .none;
}

test vectorReturn {
    try std.testing.expectEqual(.reference, vectorReturn("?GetLocation@ScriptInterfaceImp@@UAEABVVector3@@H@Z"));
    try std.testing.expectEqual(.value, vectorReturn("?GetMainEnemyBaseLocation@ScriptInterfaceImp@@UAE?AVVector3@@H@Z"));
    try std.testing.expectEqual(.none, vectorReturn("?SetVelocity@ScriptInterfaceImp@@UAEXHABVVector3@@@Z"));
}
