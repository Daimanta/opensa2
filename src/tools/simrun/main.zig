//! simrun: headless simulation smoke test.
//!
//!   simrun [--data <install>] [--players race[:side[:easy|medium|hard[:original|opensa2]]],...]
//!          [--ai-all] [--seed n] [--once] [--swap-starts] [map] [ticks]
//!
//! `--ai-all` gives team 1 to a computer player too, with the first
//! player's difficulty and style; `--once` skips the determinism rerun.
//! With `--ai-all` the last line is "result: <winner team or 0> ..."
//!
//! Loads a map, orders every movable team-1 unit to the map centre, runs
//! the simulation twice and reports whether the state hashes match.

const std = @import("std");
const armada = @import("armada");
const sim = armada.sim;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var data: ?[]const u8 = null;
    var map_name: []const u8 = "a2_fed01";
    var ticks: usize = 600;
    var positional: usize = 0;
    var players: ?[]const sim.skirmish.Player = null;
    var ai_all = false;
    // --swap-starts: the first two players trade start locations.
    var swap_starts = false;
    var seed: u64 = 1;
    var runs: usize = 2;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--data") and i + 1 < args.len) {
            i += 1;
            data = args[i];
        } else if (std.mem.eql(u8, args[i], "--ai-all")) {
            ai_all = true;
        } else if (std.mem.eql(u8, args[i], "--swap-starts")) {
            swap_starts = true;
        } else if (std.mem.eql(u8, args[i], "--once")) {
            runs = 1;
        } else if (std.mem.eql(u8, args[i], "--seed") and i + 1 < args.len) {
            i += 1;
            seed = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--players") and i + 1 < args.len) {
            i += 1;
            players = try sim.skirmish.parsePlayers(arena, args[i]);
        } else {
            if (positional == 0) map_name = args[i] else ticks = std.fmt.parseInt(usize, args[i], 10) catch ticks;
            positional += 1;
        }
    }

    if (swap_starts) if (players) |ps| if (ps.len >= 2) {
        const m = @constCast(ps);
        m[0].start = 2;
        m[1].start = 1;
    };

    var install = try armada.install.open(io, data, init.environ_map);
    defer install.close(io);
    var odf_dir = try armada.files.openDir(io, install.dir, "odf");
    var db = armada.odf.Database.init(gpa);
    defer db.deinit();
    try db.loadDir(io, odf_dir);
    odf_dir.close(io);
    var bzn_dir = try armada.files.openDir(io, install.dir, "bzn");
    defer bzn_dir.close(io);
    const file = try std.fmt.allocPrint(arena, "{s}.bzn", .{map_name});
    const map = try armada.bzn.parse(arena, try bzn_dir.readFileAlloc(io, file, arena, .limited(256 * 1024 * 1024)));
    var tech_dir = try armada.files.openDir(io, install.dir, "techtree");
    defer tech_dir.close(io);
    const tech = (try sim.economy.loadTechTree(arena, io, tech_dir, try std.fmt.allocPrint(arena, "{s}.tt", .{map_name}))) orelse
        try sim.economy.loadTechTree(arena, io, tech_dir, "tech1.tt");

    var table = sim.types.Table.init(gpa, &db);
    defer table.deinit();
    var sod_dir = try armada.files.openDir(io, install.dir, "SOD");
    defer sod_dir.close(io);
    var sizes = try sim.types.Sizes.init(gpa, io, sod_dir);
    defer sizes.deinit();
    table.sizes = &sizes;

    // The computer players' AIP plans (AI/AIPs), as the game loads them
    // for instant action; without them they fall back to the simple AI.
    var aip_lib: sim.aip.Library = .{};
    if (players != null) if (armada.files.openDir(io, install.dir, "AI")) |ai_dir| {
        var d = ai_dir;
        defer d.close(io);
        if (armada.files.openDir(io, d, "AIPs")) |aips_dir| {
            var a = aips_dir;
            defer a.close(io);
            aip_lib = sim.aip.loadLibrary(arena, io, a) catch .{};
        } else |_| {}
    } else |_| {};

    // RTS_CFG.h's population levels (cfgPOP_*), as the game's setup
    // reads them: without them colonies get no colonists.
    var pop_levels: [5]f32 = @splat(0);
    var handicap: sim.skirmish.AiHandicap = .{};
    if (install.dir.readFileAlloc(io, "RTS_CFG.h", arena, .limited(4 * 1024 * 1024))) |src| {
        var config: armada.cfg.Config = .{};
        armada.cfg.parse(arena, &config, "RTS_CFG.h", src, null) catch {};
        handicap = sim.skirmish.AiHandicap.fromConfig(&config);
        const pop_keys = [_][]const u8{ "cfgPOP_SPARSE", "cfgPOP_LIGHT", "cfgPOP_MEDIUM", "cfgPOP_HEAVY" };
        for (pop_keys, 1..) |k, level| if (config.getFloat(k)) |v| {
            pop_levels[level] = @floatCast(v);
        };
    } else |_| {}

    var hashes: [2]u64 = undefined;
    for (hashes[0..runs], 0..) |*h, run| {
        var world = sim.World.init(gpa, seed);
        defer world.deinit();
        world.pop_levels = pop_levels;
        if (players) |ps| {
            try sim.skirmish.start(&world, &table, &db, &map, .{ .players = ps, .handicap = handicap });
            world.aips = &aip_lib;
            // Player 1 as a medium computer player too.
            if (ai_all) {
                world.setComputer(1, .{ .difficulty = ps[0].difficulty, .race = sim.ai.raceIndex(ps[0].race), .style = ps[0].style });
                handicap.apply(&world, 1, ps[0].difficulty, 1, 1);
            }
            // SIMRUN_STYLE=opensa2: every computer player is ours.
            if (init.environ_map.get("SIMRUN_STYLE") != null) for (&world.ai) |*x| if (x.*) |*st| {
                st.style = .opensa2;
            };
            // SIMRUN_TACTICS<team>=colonize,crew_base: OpenSA2 strategies
            // for that team (aibuild.Tactics).
            for (1..3) |team| {
                var key_buf: [24]u8 = undefined;
                const key = std.fmt.bufPrint(&key_buf, "SIMRUN_TACTICS{d}", .{team}) catch continue;
                const v = init.environ_map.get(key) orelse continue;
                const st = &(world.ai[team] orelse continue);
                var it = std.mem.tokenizeScalar(u8, v, ',');
                while (it.next()) |name| {
                    inline for (@typeInfo(sim.aibuild.Tactics).@"struct".field_names) |f| {
                        if (std.mem.eql(u8, name, f)) @field(st.tactics, f) = true;
                    }
                }
                std.debug.print("team {d} tactics: {s}\n", .{ team, v });
            }
        } else {
            try sim.loadMap(&world, &table, &map);
            world.setStartingResources(sim.economy.default_starting);
        }
        var center: [3]f32 = .{ 0, 0, 0 };
        for (world.entities.items) |e| {
            center[0] += e.position[0];
            center[2] += e.position[2];
        }
        const n: f32 = @floatFromInt(@max(world.entities.items.len, 1));
        center = .{ center[0] / n, 0, center[2] / n };
        var movers: usize = 0;
        // (Not when a computer player has team 1: it gives its own orders.)
        if (!ai_all) for (world.entities.items) |e| if (e.team == 1 and e.movement.canMove()) {
            world.order(e.id, center);
            movers += 1;
        };
        // Economy smoke test: every team-1 builder that can build a
        // freighter queues one.
        world.tech = tech;
        if (ai_all) {
            // Watch the computer players: no scripted orders below.
            var seen_destroyed: usize = 0;
            // Where each team starts (its first station), with z down as
            // on the minimap.
            for (1..world.teams.len) |st_team| for (world.entities.items) |*e| {
                if (e.team != @as(i32, @intCast(st_team)) or !e.alive) continue;
                const et = e.object_type orelse continue;
                if (et.movement.canMove()) continue;
                std.debug.print("team {d} starts at ({d:.0}, {d:.0})\n", .{ st_team, e.position[0], e.position[2] });
                break;
            };
            // SIMRUN_DUMP: every object on the map at the start.
            if (run == 0 and init.environ_map.get("SIMRUN_DUMP") != null) for (1..5) |cam| if (sim.skirmish.startPoint(&map, cam)) |q| {
                std.debug.print("camera {d} at {d:.0} {d:.0}\n", .{ cam, q[0], q[2] });
            };
            if (run == 0 and init.environ_map.get("SIMRUN_DUMP") != null) for (world.entities.items) |*e| {
                const et = e.object_type orelse continue;
                std.debug.print("obj {s} {t} team {d} at {d:.0} {d:.0} r {d:.0}\n", .{ e.odf, et.kind, e.team, e.position[0], e.position[2], sim.World.radiusOf(e) });
            };
            const log_deaths = init.environ_map.get("SIMRUN_DEATHS") != null;
            // SIMRUN_TRACK=<odf prefix>: every 30 s each such unit, how far
            // it is from its own team's start and the nearest enemy's, and
            // what it is doing.
            const track = init.environ_map.get("SIMRUN_TRACK");
            var starts: [sim.economy.max_teams]?[3]f32 = @splat(null);
            for (1..world.teams.len) |st_team| for (world.entities.items) |*e| {
                if (e.team != @as(i32, @intCast(st_team)) or !e.alive) continue;
                if (starts[st_team] == null) starts[st_team] = e.position;
            };
            for (0..ticks) |t| {
                // A side wiped out (nothing finished left standing) ends it.
                if (t % 100 == 0 and t > 0) {
                    const v = values(&world);
                    var left: usize = 0;
                    for (1..v.len) |team| if (v[team] > 0) {
                        left += 1;
                    };
                    if (left <= 1) break;
                }
                world.step();
                // SIMRUN_DEATHS: each craft lost, with where and by whom.
                if (log_deaths) while (seen_destroyed < world.destroyed.items.len) : (seen_destroyed += 1) {
                    const id = world.destroyed.items[seen_destroyed];
                    const e = world.get(id) orelse continue;
                    const by = if (world.get(e.last_attacker)) |a| a.odf else "?";
                    std.debug.print("  [{d:.1}s] lost team {d} {s} at ({d:.0}, {d:.0}) by {s}{s}\n", .{ @as(f32, @floatFromInt(t)) / 10, e.team, e.odf, e.position[0], e.position[2], by, if (e.scout_fleeing) " (fleeing)" else "" });
                };
                if (track) |prefix| if (run == 0 and t % 300 == 0) for (world.entities.items) |*e| {
                    if (!e.alive or e.team <= 0 or !std.ascii.startsWithIgnoreCase(e.odf, prefix)) continue;
                    const own = starts[@intCast(e.team)] orelse e.position;
                    var enemy_d: f32 = std.math.inf(f32);
                    for (starts, 0..) |sp, k| if (sp) |q| if (k != @as(usize, @intCast(e.team))) {
                        const dx = q[0] - e.position[0];
                        const dz = q[2] - e.position[2];
                        enemy_d = @min(enemy_d, @sqrt(dx * dx + dz * dz));
                    };
                    const ox = own[0] - e.position[0];
                    const oz = own[2] - e.position[2];
                    const target = if (e.attack) |a| if (world.get(a)) |x| x.odf else "?" else "-";
                    var fleet: []const u8 = "-";
                    if (world.scheduler[@intCast(e.team)]) |sch| for (sch.fleets.items) |*f| {
                        if (std.mem.indexOfScalar(u32, f.ships.items, e.id) != null) fleet = @tagName(f.kind);
                    };
                    std.debug.print("  [{d:.0}s] team {d} {s} ({t}) #{d} at ({d:.0}, {d:.0}): {d:.0} from home, {d:.0} from the nearest enemy start; duty {t}, fleet {s}, job {s}, attacking {s}{s}{s}, health {d:.0}\n", .{ @as(f32, @floatFromInt(t)) / 10, e.team, e.odf, e.object_type.?.kind, e.id, e.position[0], e.position[2], @sqrt(ox * ox + oz * oz), enemy_d, e.duty, fleet, if (e.job != null) "yes" else "no", target, if (e.goal != null) ", moving" else "", if (e.self_goal) " (own goal)" else "", e.health });
                    if (e.job) |j| std.debug.print("      job {s} site ({d:.0}, {d:.0}) {d:.0} away{s}\n", .{ j.object_type.odf, j.site[0], j.site[2], sim.World.distance(e.position, j.site), if (j.orbit != null) " orbit" else "" });
                    if (e.goal) |g| std.debug.print("      goal ({d:.0}, {d:.0}) alert {t} autonomy {t} post {any}\n", .{ g[0], g[2], e.alert, e.move_autonomy, e.post });
                };
                // SIMRUN_SCOUTS: every 5 s each scout, where it is and why.
                if (init.environ_map.get("SIMRUN_SCOUTS") != null and t % 50 == 0) for (world.entities.items) |*e| {
                    const ty = e.object_type orelse continue;
                    if (!e.alive or !ty.scout or e.team <= 0) continue;
                    var fleet: []const u8 = "-";
                    if (world.scheduler[@intCast(e.team)]) |sch| for (sch.fleets.items) |*f| {
                        if (std.mem.indexOfScalar(u32, f.ships.items, e.id) != null) fleet = @tagName(f.kind);
                    };
                    std.debug.print("  [{d:.0}s] team {d} {s} at ({d:.0}, {d:.0}) fleet {s} duty {t} radius {d:.0}{s}{s}\n", .{ @as(f32, @floatFromInt(t)) / 10, e.team, ty.odf, e.position[0], e.position[2], fleet, e.duty, e.scout_radius, if (e.goal != null) " moving" else "", if (e.special_forces) " sf" else "" });
                };
                // The standing at 40 minutes, before the endgame strategy.
                if (run == 0 and t + 1 == 24000) {
                    const v = values(&world);
                    std.debug.print("at 40 min: value", .{});
                    for (1..v.len) |team| if (world.active[team]) std.debug.print(" team {d} {d:.0}", .{ team, v[team] });
                    std.debug.print("\n", .{});
                }
                if (run == 0 and t % 600 == 599) {
                    std.debug.print("t={d}s:", .{(t + 1) / 10});
                    for (1..5) |team| {
                        var ships: usize = 0;
                        var stations: usize = 0;
                        for (world.entities.items) |e| if (e.alive and e.team == @as(i32, @intCast(team))) {
                            if (e.movement.canMove()) ships += 1 else stations += 1;
                        };
                        if (ships + stations > 0) std.debug.print("  team {d}: {d} ships {d} stations dil {d:.0} metal {d:.0} lat {d:.0} bio {d:.0} crew {d:.0} officers {d:.0}", .{ team, ships, stations, world.teams[team].dilithium, world.teams[team].metal, world.teams[team].latinum, world.teams[team].biomatter, world.teams[team].crew, world.teams[team].officers });
                        if (ships + stations > 0) if (world.ai[team]) |st| std.debug.print(" [ai {t} stop {d} at {d} tech {d}]", .{ st.strategy, st.building.stop, st.building.stop_at, st.building.tech_level });
                        // Colonisation: colony ships (and what they do),
                        // planets colonised and their colonists.
                        if (ships + stations > 0) {
                            var colony: usize = 0;
                            var colonising: usize = 0;
                            var planets: usize = 0;
                            var people: f32 = 0;
                            for (world.entities.items) |e| if (e.alive) {
                                const et = e.object_type orelse continue;
                                if (e.team == @as(i32, @intCast(team)) and et.colony_ship) {
                                    colony += 1;
                                    if (e.duty == .colonize) colonising += 1;
                                }
                                if (et.kind == .planet and e.colonized_by == @as(i32, @intCast(team))) {
                                    planets += 1;
                                    people += e.population;
                                }
                            };
                            std.debug.print(" colony ships {d} ({d} colonising) planets {d} pop {d:.0}", .{ colony, colonising, planets, people });
                        }
                    }
                    std.debug.print("  destroyed {d}\n", .{world.destroyed.items.len});
                    // SIMRUN_METAL: metal gathered (total and this
                    // minute), spent, and what mines it, per team.
                    if (init.environ_map.get("SIMRUN_METAL") != null) for (1..5) |team| {
                        const ti: i32 = @intCast(team);
                        if (!world.active[team]) continue;
                        const got = world.log.get(.metal_gathered, ti);
                        const S = struct {
                            var last: [8]f32 = @splat(0);
                        };
                        var orbitals: usize = 0;
                        var extracting: usize = 0;
                        var metal_miners: usize = 0;
                        for (world.entities.items) |e| if (e.alive and e.team == ti) {
                            const et = e.object_type orelse continue;
                            if (et.orbital_multiplier > 0 and e.complete()) {
                                orbitals += 1;
                                if (e.extracting != 0) extracting += 1;
                            }
                            if (e.cargo_kind == .metal and e.mine_state != .off) metal_miners += 1;
                        };
                        std.debug.print("    metal team {d}: gathered {d:.0} (+{d:.0}/min) spent {d:.0} stock {d:.0} orbitals {d} ({d} extracting) metal freighters {d}\n", .{ team, got, got - S.last[team], world.log.get(.metal_spent, ti), world.teams[team].metal, orbitals, extracting, metal_miners });
                        S.last[team] = got;
                    };
                    // SIMRUN_VERBOSE=<team> (1 when not a number).
                    if (init.environ_map.get("SIMRUN_VERBOSE")) |v| {
                        const vt: usize = std.math.clamp(std.fmt.parseInt(usize, v, 10) catch 1, 1, world.teams.len - 1);
                        const r = world.teams[vt];
                        std.debug.print("    team {d} metal {d:.0} crew {d:.0} officers {d:.0}:", .{ vt, r.metal, r.crew, r.officers });
                        for (world.entities.items) |e| if (e.alive and e.team == @as(i32, @intCast(vt))) std.debug.print(" {s}{s}", .{ e.odf, if (e.queueLen() > 0) "*" else "" });
                        std.debug.print("\n", .{});
                    }
                }
            }
            h.* = world.hash();
            if (run == 0) {
                const v = values(&world);
                var alive: usize = 0;
                var best: usize = 0;
                for (1..v.len) |team| if (v[team] > 0) {
                    alive += 1;
                    if (best == 0 or v[team] > v[best]) best = team;
                };
                std.debug.print("result: {d} by {s} at {d}s; value", .{ best, if (alive <= 1) "elimination" else "value", world.tick / 10 });
                for (1..v.len) |team| if (world.active[team]) std.debug.print(" team {d} {d:.0}", .{ team, v[team] });
                std.debug.print("\n", .{});
            }
            continue;
        }
        var queued: usize = 0;
        for (world.entities.items) |e| if (e.team == 1 and e.alive) {
            for (e.object_type.?.build_items) |item| {
                const t = try table.get(item);
                if (t.miner == null) continue;
                world.queueBuild(&table, e.id, item) catch continue;
                queued += 1;
                break;
            }
        };
        var moons: usize = 0;
        var docks: usize = 0;
        for (world.entities.items) |e| {
            if (e.object_type.?.resource != null) moons += 1;
            if (e.team == 1 and e.object_type.?.dock_rates[0] > 0) docks += 1;
        }
        if (run == 0 and players != null) {
            for (world.entities.items) |e| if (e.team > 0) std.debug.print("  team {d}: {s} at ({d:.0}, {d:.0})\n", .{ e.team, e.odf, e.position[0], e.position[2] });
        }
        if (run == 0) std.debug.print("{d} moons, {d} team-1 mining stations, {d} freighters queued\n", .{ moons, docks, queued });
        for (0..ticks) |_| world.step();
        h.* = world.hash();
        if (run == 0) {
            std.debug.print("{s}: {d} entities, {d} team-1 movers ordered to ({d:.0}, {d:.0}); {d} ticks ({d:.0} s)\n", .{
                map_name, world.entities.items.len, movers, center[0], center[2], ticks, @as(f32, @floatFromInt(ticks)) * sim.dt,
            });
            var kinds: [std.enums.values(sim.types.Kind).len]usize = @splat(0);
            for (world.entities.items) |e| kinds[@backingInt(e.object_type.?.kind)] += 1;
            std.debug.print("  by kind:", .{});
            for (kinds, 0..) |count, k| if (count > 0) std.debug.print(" {t} {d}", .{ @as(sim.types.Kind, @fromBackingInt(@intCast(k))), count });
            std.debug.print("\n", .{});
            var miners: usize = 0;
            var cargo: f32 = 0;
            for (world.entities.items) |e| if (e.team == 1 and e.object_type.?.miner != null) {
                miners += 1;
                cargo += e.cargo;
            };
            std.debug.print("  team 1: dilithium {d:.0} (started {d:.0}), {d} freighters carrying {d:.0}\n", .{ world.teams[1].dilithium, sim.economy.default_starting.dilithium, miners, cargo });
            var shown: usize = 0;
            for (world.entities.items) |e| if (e.team == 1 and e.movement.canMove() and shown < 5) {
                std.debug.print("  {s:<12} speed {d:>5.1}  at ({d:.0}, {d:.0})  {s}\n", .{ e.odf, e.movement.max_speed, e.position[0], e.position[2], if (e.target == null) "arrived" else "moving" });
                shown += 1;
            };
        }
    }
    if (runs == 2) std.debug.print("state hash run 1: {x}\nstate hash run 2: {x}\ndeterministic: {}\n", .{ hashes[0], hashes[1], hashes[0] == hashes[1] });
}

/// What each team has standing: the build cost of its live, finished
/// ships and stations (all resources added up).
fn values(w: *const sim.World) [sim.economy.max_teams]f32 {
    var v: [sim.economy.max_teams]f32 = @splat(0);
    for (w.entities.items) |*e| {
        if (!e.alive or e.team <= 0 or !e.complete()) continue;
        const t = e.object_type orelse continue;
        if (t.kind != .ship and !sim.types.isStation(t.kind)) continue;
        const c = t.costs;
        v[@intCast(e.team)] += c.dilithium + c.metal + c.latinum + c.biomatter;
    }
    return v;
}
