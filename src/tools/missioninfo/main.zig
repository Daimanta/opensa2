//! missioninfo: what the campaign's mission scripts need from a loader.
//!
//!   missioninfo [--data <install>] [mission]   e.g. a2_fed01
//!   missioninfo [--data <install>] --check     map every mission's DLLs
//!   missioninfo [--data <install>] --load <mission> [--seconds <n>]
//!                       load and initialise them, then run the rule
//!                       engine for n seconds (default 60) and print the
//!                       rules that fire (any host: the DLLs run in the
//!                       x86 interpreter); --trace <s> prints every
//!                       interface call from mission time s on; --skip
//!                       <s> presses Space (skips the cutscene) then;
//!                       --units lists the player's units; --do
//!                       "<s>:<command>" acts as the player at mission time
//!                       s (repeatable): move <unit> <x> <z>, attack <unit>
//!                       <target>, build <builder> <odf>, construct <unit>
//!                       <odf> <x> <z>, trade <ship> <station> <cargo>,
//!                       give <team> <cargo> <amount> (as if traded),
//!                       status, where <unit>, crew <unit> <n>. Units: id, map label or
//!                       new:<odf>; --save-at <s> --save-file <f> writes
//!                       a saved game at mission time s; --load-file <f>
//!                       loads one after ScriptInit; both print a digest
//!                       of the state at the end (DIGEST).
//!
//! Lists, for each missions/<mission>S.dsl and <mission>R.drl (32-bit x86
//! DLLs), the exports the game calls and the imports a host has to
//! provide; without a mission name, a summary over all of them.

const std = @import("std");
const armada = @import("armada");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var data: ?[]const u8 = null;
    var only: ?[]const u8 = null;
    var mode: enum { list, check, load } = .list;
    var seconds: usize = 60;
    var trace: ?f64 = null;
    var save_at: ?f64 = null;
    var save_file: ?[]const u8 = null;
    var load_file: ?[]const u8 = null;
    var skip: ?f64 = null;
    var actions: std.ArrayList(Action) = .empty;
    var list_units = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--data") and i + 1 < args.len) {
            i += 1;
            data = args[i];
        } else if (std.mem.eql(u8, args[i], "--check")) {
            mode = .check;
        } else if (std.mem.eql(u8, args[i], "--seconds") and i + 1 < args.len) {
            i += 1;
            seconds = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--do") and i + 1 < args.len) {
            i += 1;
            const colon = std.mem.indexOfScalar(u8, args[i], ':') orelse {
                std.debug.print("--do needs <seconds>:<command>, e.g. 45:move 913 3000 2000\n", .{});
                return;
            };
            try actions.append(arena, .{ .at = try std.fmt.parseFloat(f64, args[i][0..colon]), .cmd = args[i][colon + 1 ..] });
        } else if (std.mem.eql(u8, args[i], "--units")) {
            list_units = true;
        } else if (std.mem.eql(u8, args[i], "--skip") and i + 1 < args.len) {
            i += 1;
            skip = try std.fmt.parseFloat(f64, args[i]);
        } else if (std.mem.eql(u8, args[i], "--trace") and i + 1 < args.len) {
            i += 1;
            trace = try std.fmt.parseFloat(f64, args[i]);
        } else if (std.mem.eql(u8, args[i], "--save-at") and i + 1 < args.len) {
            i += 1;
            save_at = try std.fmt.parseFloat(f64, args[i]);
        } else if (std.mem.eql(u8, args[i], "--save-file") and i + 1 < args.len) {
            i += 1;
            save_file = args[i];
        } else if (std.mem.eql(u8, args[i], "--load-file") and i + 1 < args.len) {
            i += 1;
            load_file = args[i];
        } else if (std.mem.eql(u8, args[i], "--load")) {
            mode = .load;
        } else only = args[i];
    }
    var install = try armada.install.open(io, data, init.environ_map);
    defer install.close(io);
    var dir = try armada.files.openDir(io, install.dir, "missions");
    defer dir.close(io);

    switch (mode) {
        .list => {},
        .check => return checkAll(arena, io, dir),
        .load => {
            const stem = only orelse {
                std.debug.print("--load needs a mission, e.g. a2_fed01\n", .{});
                return;
            };
            var m = armada.script.host.Mission.load(arena, io, install.dir, dir, stem) catch |err| {
                std.debug.print("{s}: {t}{s}\n", .{ stem, err, if (err == error.UnsupportedHost) "" else "" });
                return;
            };
            defer m.unload();
            m.state.trace_from = trace;

            // The mission's map, as the world the scripts act on.
            const gpa = init.gpa;
            var odf_dir = try armada.files.openDir(io, install.dir, "odf");
            var db = armada.odf.Database.init(gpa);
            defer db.deinit();
            try db.loadDir(io, odf_dir);
            odf_dir.close(io);
            var bzn_dir = try armada.files.openDir(io, install.dir, "bzn");
            defer bzn_dir.close(io);
            const map_file = try armada.script.host.missionMap(arena, io, bzn_dir, stem);
            const map = try armada.bzn.parse(arena, try bzn_dir.readFileAlloc(io, map_file, arena, .limited(256 * 1024 * 1024)));
            var table = armada.sim.types.Table.init(gpa, &db);
            defer table.deinit();
            var world = armada.sim.World.init(gpa, 1);
            defer world.deinit();
            try armada.sim.loadMap(&world, &table, &map);
            // The mission's own tech tree, else the base one, as in the game.
            var tech_dir = try armada.files.openDir(io, install.dir, "techtree");
            defer tech_dir.close(io);
            world.tech = (armada.sim.economy.loadTechTree(arena, io, tech_dir, try std.fmt.allocPrint(arena, "{s}.tt", .{stem})) catch null) orelse
                try armada.sim.economy.loadTechTree(arena, io, tech_dir, "tech1.tt");
            // Teams start with their race's starting resources (else the
            // RTS_CFG.h defaults); the script may override them (a2_fed01
            // gives the Borg 5000/5000).
            try armada.sim.setMissionStarting(&world, &table, &map, armada.sim.economy.default_starting);
            var game = armada.script.game.Game.init(gpa, &world, &table, map.paths);
            defer game.deinit();
            const assets = armada.script.assets.Assets.init(gpa, io, install.dir) catch null;
            defer if (assets) |x| x.deinit();
            game.assets = assets;
            m.attachGame(&game);
            std.debug.print("map {s}: {d} objects\n", .{ map_file, world.entities.items.len });

            std.debug.print("{s}: loaded and initialised; script at 0x{x}, rules at 0x{x}\n", .{ stem, m.script.base, if (m.rules) |r| r.base else 0 });
            std.debug.print("interface: {d} methods; running ScriptInit...\n", .{m.slots.len});
            m.init() catch |err| std.debug.print("ScriptInit: {t}\n", .{err});
            var called: usize = 0;
            for (m.calls) |c| called += @intFromBool(c > 0);
            std.debug.print("ScriptInit returned; {d} different interface methods called\n", .{called});
            var snap_arena = std.heap.ArenaAllocator.init(gpa);
            defer snap_arena.deinit();
            const snap_ctx: armada.script.snapshot.Ctx = .{ .arena = snap_arena.allocator(), .gpa = gpa, .table = &table, .machine = m.machine, .game = &game };
            if (load_file) |f| {
                const bytes = try std.Io.Dir.cwd().readFileAlloc(io, f, arena, .limited(512 * 1024 * 1024));
                const tree = try armada.jsonsave.parse(arena, bytes);
                try armada.script.snapshot.readMission(tree, snap_ctx, &world, &m, &game);
                std.debug.print("loaded {s} at mission time {d:.1}\n", .{ f, m.engine().time });
            }
            const e = m.engine();
            if (list_units) printUnits(&world);
            std.debug.print("{d} rules, {d} variables; running {d} s of mission time at 10 Hz...\n", .{ e.rules.items.len, e.vars.items.len, seconds });
            var frames: usize = 0;
            while (frames < seconds * 10) : (frames += 1) {
                // Script first, then the world (Program::GameProcess).
                game.update();
                m.update(0.1);
                world.step();
                // --do: the player's actions due now.
                for (actions.items) |*act| if (!act.done and m.engine().time >= act.at) {
                    act.done = true;
                    std.debug.print("  [{d:.1}s] (player: {s})\n", .{ m.engine().time, act.cmd });
                    runAction(&world, &table, act.cmd) catch |err| std.debug.print("    -> {t}\n", .{err});
                };
                // --skip: the player presses Space at that time.
                if (skip) |t| if (m.engine().time >= t) {
                    if (game.presentation.cineractive) {
                        std.debug.print("  [{d:.1}s] (player skips the cutscene)\n", .{m.engine().time});
                        m.cancelCineractive();
                    }
                    skip = null;
                };
                if (trace != null) std.debug.print("  fade {d:.1}s {d:.2}{s}\n", .{ m.engine().time, game.presentation.darkness(), if (game.presentation.cineractive) " cine" else "" });
                // Headless: nobody to press Enter; show what would be
                // shown or played.
                const p = &game.presentation;
                if (p.waiting_for_enter) m.pressEnter();
                for (p.sounds.items) |snd| std.debug.print("  [{d:.1}s] sound {s}\n", .{ m.engine().time, snd.file });
                p.sounds.clearRetainingCapacity();
                p.stopped.clearRetainingCapacity();
                if (p.music) |f| std.debug.print("  [{d:.1}s] music {s}\n", .{ m.engine().time, f });
                p.music = null;
                if (save_at) |t| if (m.engine().time >= t) {
                    save_at = null;
                    var out: std.Io.Writer.Allocating = .init(gpa);
                    defer out.deinit();
                    var jw: std.json.Stringify = .{ .writer = &out.writer };
                    try jw.beginObject();
                    try armada.script.snapshot.writeMission(&jw, snap_ctx, &world, &m, &game);
                    try jw.endObject();
                    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = save_file orelse "mission.sav", .data = out.written() });
                    std.debug.print("saved at mission time {d:.1}: {d} bytes\n", .{ m.engine().time, out.written().len });
                };
            }
            {
                var h = std.hash.Wyhash.init(0);
                for (world.entities.items) |ent| {
                    h.update(std.mem.asBytes(&ent.position));
                    h.update(std.mem.asBytes(&ent.health));
                    h.update(std.mem.asBytes(&ent.alive));
                }
                h.update(std.mem.asBytes(&world.teams));
                for (m.engine().rules.items) |rl| h.update(std.mem.asBytes(&rl.fires));
                std.debug.print("DIGEST {x} at {d:.1}s, tick {d}, {d} entities\n", .{ h.final(), m.engine().time, world.tick, world.entities.items.len });
            }
            for (1..9) |t| {
                const team: i32 = @intCast(t);
                const units = game.countUnits(team, null);
                const r = world.teams[t];
                if (units > 0) std.debug.print("  team {d}: {d} units ({d} stations, {d} capital ships), dilithium {d:.0}, metal {d:.0}{s}\n", .{ team, units, game.countStations(team), game.countCapitalShips(team), r.dilithium, r.metal, if (world.ai[t] != null) ", computer player" else "" });
            }
            called = 0;
            for (m.calls) |c| called += @intFromBool(c > 0);
            var fired: usize = 0;
            for (e.rules.items) |r| fired += @intFromBool(r.fires > 0);
            if (fired < e.rules.items.len) {
                std.debug.print("never fired:", .{});
                for (e.rules.items) |r| if (r.fires == 0) std.debug.print(" {s}", .{r.nameSlice()});
                std.debug.print("\n", .{});
            }
            std.debug.print("after {d:.0} s: {d} of {d} rules have fired, {d} satisfied now, {d} timers running; {d} different interface methods called\n", .{ e.time, fired, e.rules.items.len, e.satisfied.items.len, e.timers.items.len, called });
            const outcome = if (game.outcome) |o| (if (o.success) "succeeded" else "failed") else "running";
            if (game.outcome) |o| std.debug.print("mission {s}: \"{s}\"\n", .{ outcome, o.text });
            std.debug.print("SUMMARY {s}: {d}/{d} rules fired, {d} methods, mission {s}\n", .{ stem, fired, e.rules.items.len, called, outcome });
            // Interface methods the scripts called that nothing handles yet.
            for (world.entities.items) |ent| if (ent.colonized_by >= 0)
                std.debug.print("  planet {s} colonized by team {d}: {d:.0} colonists\n", .{ ent.label, ent.colonized_by, ent.population });
            const st = m.state;
            var n_unhandled: usize = 0;
            for (st.unhandled) |c| {
                if (c > 0) n_unhandled += 1;
            }
            std.debug.print("UNHANDLED {s}: {d} methods\n", .{ stem, n_unhandled });
            for (st.unhandled, 0..) |c, k| if (c > 0) std.debug.print("  {s} x{d}  {s}\n", .{ m.slots[k].name, c, m.slots[k].symbol });
            return;
        },
    }

    var imports: std.StringArrayHashMapUnmanaged(usize) = .empty;
    var exports: std.StringArrayHashMapUnmanaged(usize) = .empty;
    var files: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const lower = try std.ascii.allocLowerString(arena, entry.name);
        if (!std.mem.endsWith(u8, lower, ".dsl") and !std.mem.endsWith(u8, lower, ".drl")) continue;
        if (only) |o| if (!std.ascii.startsWithIgnoreCase(entry.name, o)) continue;
        const bytes = try dir.readFileAlloc(io, entry.name, arena, .limited(64 * 1024 * 1024));
        const pe = armada.pe.parse(arena, bytes) catch |err| {
            std.debug.print("{s}: {t}\n", .{ entry.name, err });
            continue;
        };
        files += 1;
        if (only != null) {
            std.debug.print("{s}: machine 0x{x} base 0x{x} entry 0x{x} dll {any}, {d} sections\n", .{ entry.name, pe.machine, pe.image_base, pe.entry_rva, pe.is_dll, pe.sections.len });
            for (pe.exports) |e| std.debug.print("  export {s} (ordinal {d}, rva 0x{x})\n", .{ e.name, e.ordinal, e.rva });
            for (pe.imports) |im| std.debug.print("  import {s}!{s}\n", .{ im.dll, im.name orelse "(ordinal)" });
        }
        for (pe.exports) |e| (try exports.getOrPutValue(arena, e.name, 0)).value_ptr.* += 1;
        for (pe.imports) |im| {
            const key = try std.fmt.allocPrint(arena, "{s}!{s}", .{ im.dll, im.name orelse "(ordinal)" });
            (try imports.getOrPutValue(arena, key, 0)).value_ptr.* += 1;
        }
    }
    if (only == null) {
        std.debug.print("{d} mission DLLs\nexports:\n", .{files});
        for (exports.keys(), exports.values()) |k, v| std.debug.print("  {s} x{d}\n", .{ k, v });
        std.debug.print("imports ({d} distinct):\n", .{imports.count()});
        for (imports.keys(), imports.values()) |k, v| std.debug.print("  {s} x{d}\n", .{ k, v });
    }
}

/// Maps every mission's DLL pair (relocating the rules DLL) and checks
/// that all imports resolve.
fn checkAll(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !void {
    var stems: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name.len > 5 and std.ascii.endsWithIgnoreCase(entry.name, "S.dsl"))
            try stems.append(arena, try arena.dupe(u8, entry.name[0 .. entry.name.len - 5]));
    }
    var ok: usize = 0;
    for (stems.items) |stem| {
        const r = armada.script.host.check(arena, io, dir, stem) catch |err| {
            std.debug.print("{s}: {t}\n", .{ stem, err });
            continue;
        };
        ok += 1;
        std.debug.print("{s}: ok ({d} KERNEL32 imports, {d} from the script DLL, rules relocated by 0x1000000)\n", .{ stem, r.kernel32_imports, r.sibling_imports });
    }
    std.debug.print("{d}/{d} missions map cleanly\n", .{ ok, stems.items.len });
}

const Action = struct { at: f64, cmd: []const u8, done: bool = false };

fn printUnits(world: *armada.sim.World) void {
    std.debug.print("units (id odf label at x z, team):\n", .{});
    for (world.entities.items) |e| {
        if (!e.alive or e.team <= 0) continue;
        std.debug.print("  {d} {s} {s} at {d:.0} {d:.0} team {d}\n", .{ e.id, e.odf, e.label, e.position[0], e.position[2], e.team });
    }
}

/// A unit by id, map label, or new:<odf> (the newest of that type).
fn unitRef(world: *armada.sim.World, ref: []const u8) ?u32 {
    if (std.fmt.parseInt(u32, ref, 10)) |id| return id else |_| {}
    if (std.mem.startsWith(u8, ref, "new:")) {
        var best: ?u32 = null;
        for (world.entities.items) |e| if (e.alive and std.ascii.eqlIgnoreCase(e.odf, ref[4..])) {
            best = e.id;
        };
        return best;
    }
    for (world.entities.items) |e| if (e.alive and std.ascii.eqlIgnoreCase(e.label, ref)) return e.id;
    return null;
}

fn runAction(world: *armada.sim.World, table: *armada.sim.types.Table, cmd: []const u8) !void {
    var it = std.mem.tokenizeScalar(u8, cmd, ' ');
    const verb = it.next() orelse return error.EmptyCommand;
    const eql = std.mem.eql;
    if (eql(u8, verb, "status")) {
        const r = world.teams[1];
        const r2 = world.teams[2];
        std.debug.print("    team 1: dilithium {d:.0} metal {d:.0} latinum {d:.0} crew {d:.0}; sent to team 2: dilithium {d:.0} metal {d:.0} latinum {d:.0}\n", .{ r.dilithium, r.metal, r.latinum, r.crew, world.traded[1][2][@backingInt(armada.sim.TradeCargo.dilithium)], world.traded[1][2][@backingInt(armada.sim.TradeCargo.metal)], world.traded[1][2][@backingInt(armada.sim.TradeCargo.latinum)] });
        std.debug.print("    team 2: dilithium {d:.0} metal {d:.0} latinum {d:.0}\n", .{ r2.dilithium, r2.metal, r2.latinum });
        printUnits(world);
        return;
    }
    if (eql(u8, verb, "give")) {
        // As if a cargo ship of team 1 unloaded it at a station of `team`.
        const team = try std.fmt.parseInt(i32, it.next() orelse return error.NoTeam, 10);
        const cargo = std.meta.stringToEnum(armada.sim.TradeCargo, it.next() orelse return error.BadCargo) orelse return error.BadCargo;
        const n = try std.fmt.parseFloat(f32, it.next() orelse return error.NoAmount);
        if (world.tradeStock(team, cargo)) |stock| stock.* += n;
        world.traded[1][@intCast(team)][@backingInt(cargo)] += n;
        return;
    }
    const unit = unitRef(world, it.next() orelse return error.NoUnit) orelse return error.NoSuchUnit;
    if (eql(u8, verb, "scanners")) {
        // Everything of team 1 that has a sensor range (what explores the
        // map for the player).
        for (world.entities.items) |*e| {
            if (!e.alive or e.team != 1) continue;
            const t = e.object_type orelse continue;
            if (t.range_scan <= 0) continue;
            std.debug.print("    {d} {s} {s} at {d:.0} {d:.0}, range {d:.0}\n", .{ e.id, t.odf, @tagName(t.kind), e.position[0], e.position[2], t.range_scan });
        }
        return;
    }
    if (eql(u8, verb, "where")) {
        const e = world.get(unit) orelse return error.NoSuchUnit;
        std.debug.print("    {d} at {d:.0} {d:.0} {d:.0}, heading {d:.2}, speed {d:.1}{s}\n", .{ unit, e.position[0], e.position[1], e.position[2], e.heading, e.speed, if (e.target != null) ", moving" else "" });
        std.debug.print("      alive {}, hidden {}, hull {d:.0} of {d:.0}, crew {d:.1}, team {d}\n", .{ e.alive, e.hidden, e.health, e.maxHull(), e.crew, e.team });
        if (e.cloaked) std.debug.print("      cloaked, detected by teams 0b{b}, seen by team 1: {}\n", .{ e.detected, e.seenBy(1) });
        if (e.goal) |g| std.debug.print("      goal {d:.0} {d:.0} {d:.0}, duty {s}\n", .{ g[0], g[1], g[2], @tagName(e.duty) });
        if (e.target) |t| std.debug.print("      target {d:.0} {d:.0} {d:.0}\n", .{ t[0], t[1], t[2] });
        return;
    }
    if (eql(u8, verb, "crew")) {
        // crew <unit> <n>: sets its crew (testing crew loss).
        const e = world.get(unit) orelse return error.NoSuchUnit;
        e.crew = try std.fmt.parseFloat(f32, it.next() orelse return error.NoCrew);
        return;
    }
    if (eql(u8, verb, "move")) {
        const x = try std.fmt.parseFloat(f32, it.next() orelse return error.NoX);
        const z = try std.fmt.parseFloat(f32, it.next() orelse return error.NoZ);
        const e = world.get(unit) orelse return error.NoSuchUnit;
        world.order(unit, .{ x, e.position[1], z });
    } else if (eql(u8, verb, "attack")) {
        world.orderAttack(unit, unitRef(world, it.next() orelse return error.NoTarget) orelse return error.NoSuchUnit);
    } else if (eql(u8, verb, "build")) {
        try world.queueBuild(table, unit, it.next() orelse return error.NoOdf);
    } else if (eql(u8, verb, "construct")) {
        const odf_name = it.next() orelse return error.NoOdf;
        const x = try std.fmt.parseFloat(f32, it.next() orelse return error.NoX);
        const z = try std.fmt.parseFloat(f32, it.next() orelse return error.NoZ);
        try world.orderConstruct(table, unit, odf_name, .{ x, 0, z });
    } else if (eql(u8, verb, "trade")) {
        const station = unitRef(world, it.next() orelse return error.NoStation) orelse return error.NoSuchUnit;
        const cargo = std.meta.stringToEnum(armada.sim.TradeCargo, it.next() orelse "goods") orelse return error.BadCargo;
        world.setTradeCargo(unit, cargo);
        world.orderTrade(unit, station);
    } else return error.UnknownCommand;
}
