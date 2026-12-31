//! A simple skirmish opponent, part of the deterministic simulation (it
//! only reads the world and issues ordinary orders, so lockstep games and
//! replays stay identical).
//!
//! Every 2 seconds each AI team: builds a mining station next to the
//! dilithium moon nearest its starbase, keeps three freighters per mining
//! station, builds a shipyard, keeps its shipyards busy with warships it
//! can afford and is allowed to build, and sends its idle warships at the
//! nearest enemy once it has a wave of them (waves grow by two, up to 15).
//!
//! Instant action computer players (a difficulty set, `w.aips` loaded)
//! follow the original's choice of AIP files instead
//! (AI::Choose_AIP_For_Each_Multi_Player_AI 0x44be50, see
//! docs/re/ai.md): their race's build list and a strategy chosen by
//! their strength against the average, whose settings drive how they
//! defend, explore and attack. The original's goal bidding and strategic
//! maps are not done; the strategies' force sizes and goal counts are.
//!
//! A team can follow a plan from the original's AIP files (mission scripts
//! load them per team): with a build list it builds what the list asks
//! for, in order, instead of the above; the plan's settings size its
//! attack waves (`min_attack_force`, `max_attack_force`) and turn attacks
//! off (`MAX_EXEC_ATTACK_BASE` and `MAX_EXEC_ATTACK` both 0). The neural
//! nets in AI/Neural are not used.

const std = @import("std");
const world_mod = @import("world.zig");
const World = world_mod.World;
const Entity = world_mod.Entity;
const types = @import("types.zig");
const economy = @import("economy.zig");
const fmath = @import("fmath.zig");
const aip = @import("aip.zig");
const aibuild = @import("aibuild.zig");
const strategic = world_mod.strategic;
const aigoals = world_mod.aigoals;
const aifleets = aigoals.aifleets;

pub const think_ticks = 20;

/// What a computer player is doing (AI+0xc0 per team in the game).
pub const Strategy = enum(u8) { none = 0, endgame = 1, defensive = 2, exploration = 3, aggressive = 4 };

/// Race names as the AIP files start (federation_instant_action_...).
const race_names = world_mod.race_names;

pub fn raceIndex(race: []const u8) u8 {
    for (race_names, 0..) |r, i| if (std.ascii.eqlIgnoreCase(r, race)) return @intCast(i);
    return 0;
}

/// Which computer player: the original's, or ours (OpenSA2), which
/// departs from it where the original stalls. See docs/re/ai.md.
pub const Style = aibuild.Style;

pub const State = struct {
    style: Style = .original,
    /// Warships needed before the next attack.
    wave: u32 = 4,
    /// Rotates through the shipyard's warship list.
    next_item: u32 = 0,
    /// AIP plan (owned by whoever loaded it).
    plan: ?*const aip.Plan = null,
    /// Instant action: the slot type (3 easy, 4 medium, 5 hard; Team+0x248
    /// in the game), 0 when not an instant action player.
    difficulty: u8 = 0,
    /// Index in `race_names`.
    race: u8 = 0,
    strategy: Strategy = .exploration,
    /// AI::ActToughIfLeftAloneToRebuild (hard only): the strength when the
    /// team went defensive or exploring (AI +0xc4), whether it acts tough
    /// (+0xc8: the hard aggressive plan and the offensive build list
    /// although weak) and its best strength since (+0xd4).
    entry_strength: f32 = 0,
    peak_strength: f32 = 0,
    tough: bool = false,
    /// The 8 x 8 map cells an explorer has reached.
    explored: u64 = 0,
    /// Ships sent exploring.
    explorers: [8]u32 = @splat(0),
    /// The tech level reached on the build list (Way_Better m_techLevel).
    tech_level: i32 = 0,
    /// The build list's progress and the bases (aibuild.zig).
    building: aibuild.Building = .{},
    /// The tick of the next strategic map update.
    map_due: u64 = 0,
    /// The tick of the last round (hits since then call for help).
    last_think: u64 = 0,
    /// OpenSA2 strategies on top of the build list and the defaults for
    /// the style and difficulty (aibuild.Tactics.forPlayer); simrun sets
    /// these to try more.
    tactics: aibuild.Tactics = .{},
};

/// The strategic maps of `team`: made at the first call, updated every
/// `recompute_strategy_period` AI rounds (ticks). Settings the strategy
/// leaves out come from `newdefault` (AIP::Load_AIP_File starts from it).
fn strategicMap(w: *World, st: *State, team: usize, plan: ?*const aip.Plan, dflt: ?*const aip.Plan) ?*strategic.Map {
    const bounds = w.bounds orelse return null;
    var fresh = false;
    if (w.strategic[team] == null) {
        const m = w.gpa.create(strategic.Map) catch return null;
        m.* = strategic.Map.init(w.gpa, bounds) catch {
            w.gpa.destroy(m);
            return null;
        };
        w.strategic[team] = m;
        fresh = true;
    }
    const m = w.strategic[team].?;
    if (fresh or w.tick >= st.map_due) {
        const P = struct {
            a: ?*const aip.Plan,
            b: ?*const aip.Plan,
            fn get(self: @This(), k: []const u8, d: f64) f64 {
                if (self.a) |x| if (x.get(k)) |v| return v;
                if (self.b) |x| if (x.get(k)) |v| return v;
                return d;
            }
        };
        const pp: P = .{ .a = plan, .b = dflt };
        strategic.update(w, m, team, .{
            .danger_diminishment = pp.get("danger_diminishment", 1),
            .relaxation_coefficient = pp.get("relaxation_coefficient", 0.5),
            .relaxation_cycles = @intFromFloat(pp.get("relaxation_cycles", 1)),
        });
        const period: u64 = @intFromFloat(@max(pp.get("recompute_strategy_period", 200), 1));
        st.map_due = w.tick + period;
    }
    return m;
}

fn isWarship(e: *const Entity) bool {
    const t = e.object_type orelse return false;
    return e.alive and e.complete() and t.kind == .ship and t.miner == null and t.build_items.len == 0 and e.weapons().len > 0 and e.movement.canMove();
}

fn isMiningStation(t: *const types.ObjectType) bool {
    return t.dock_rates[@backingInt(types.Cargo.dilithium)] > 0 and types.isStation(t.kind) and !t.movement.canMove();
}

/// One decision round for `team`.
pub fn think(w: *World, team: i32) void {
    const table = w.table orelse return;
    const ti: usize = @intCast(team);
    const st = &(w.ai[ti] orelse return);
    colonizeWhenIdle(w, team);
    var base: ?*Entity = null;
    var any_builder: ?*Entity = null;
    var constructor: ?*Entity = null;
    var constructors: usize = 0;
    var mining: usize = 0;
    var shipyards: usize = 0;
    var miners: usize = 0;
    var orbitals: usize = 0;
    for (w.entities.items) |*e| {
        if (e.team != team or !e.alive or e.special_forces) continue;
        const t = e.object_type orelse continue;
        if (t.kind == .starbase and base == null) base = e;
        if (t.build_items.len > 0 and any_builder == null) any_builder = e;
        if (t.build_items.len > 0 and e.movement.canMove()) {
            constructors += 1;
            if (e.job == null and constructor == null) constructor = e;
        }
        if (isMiningStation(t)) mining += 1;
        if (t.kind == .shipyard) shipyards += 1;
        if (t.miner != null) miners += 1;
        if (t.orbital_multiplier > 0) orbitals += 1;
    }
    // Stations under construction count as planned.
    for (w.entities.items) |*e| {
        if (e.team != team or !e.alive or e.special_forces) continue;
        if (e.job) |j| {
            if (isMiningStation(j.object_type)) mining += 1;
            if (j.object_type.kind == .shipyard) shipyards += 1;
            if (j.object_type.orbital_multiplier > 0) orbitals += 1;
        }
    }
    // Species 8472's mothership builds while moving: any builder will do.
    const home = if (base orelse any_builder) |b| b.position else return;

    if (st.plan == null and st.difficulty > 0) if (w.aips) |lib| {
        instantAction(w, table, st, team, home, lib);
        return;
    };

    // A mission's AIP (AI_Team_Load_AIP): its own build list, if it has
    // one. The original loads build lists only for instant action
    // (AI::Load_Build_List_For_Multi_Player_AI); a mission team whose
    // AIP has none builds only what the script orders, so what it is
    // given piles up (a2_fed02's ally must hold the resources the player
    // brings it: its rules read GetDilithium/GetMetal of that team).
    if (st.plan) |plan| {
        if (plan.build_list.len > 0) followBuildList(w, table, team, plan.build_list, home);
        attack(w, st, team, home);
        return;
    }

    // 0. Always have a construction ship.
    if (constructors == 0) for (w.entities.items) |*e| {
        if (e.team != team or !e.alive or e.special_forces or !e.complete() or e.movement.canMove() or e.queueLen() > 0) continue;
        if (pickBuild(w, table, e, team, isConstructor)) |item| {
            w.queueBuild(table, e.id, item) catch continue;
            break;
        }
    };

    // 1. A mining station by the nearest dilithium moon.
    if (mining == 0) if (constructor) |c| {
        if (nearestMoon(w, home)) |moon| {
            const dx = home[0] - moon.position[0];
            const dz = home[2] - moon.position[2];
            const d = @max(@sqrt(dx * dx + dz * dz), 1);
            const site: [3]f32 = .{ moon.position[0] + dx / d * 450, home[1], moon.position[2] + dz / d * 450 };
            if (pickBuild(w, table, c, team, isMiningStation)) |item| {
                w.orderConstruct(table, c.id, item, site) catch {};
                constructor = null;
            }
        }
    };
    // 2. A shipyard beside the starbase.
    if (shipyards == 0) if (constructor) |c| {
        const a = @as(f32, @floatFromInt(team)) * 1.7;
        const site: [3]f32 = .{ home[0] + fmath.sin(a) * 600, home[1], home[2] + fmath.cos(a) * 600 };
        if (pickBuild(w, table, c, team, isShipyard)) |item| w.orderConstruct(table, c.id, item, site) catch {};
    };
    // 2b. Metal: an orbital processing facility at the nearest planet with
    // metal, once the starting metal runs low.
    if (orbitals == 0 and w.teams[ti].metal < 3000) if (constructor) |c| {
        if (nearestMetalPlanet(w, home)) |planet| {
            const pr = planet.object_type.?.radius;
            const dx = home[0] - planet.position[0];
            const dz = home[2] - planet.position[2];
            const d = @max(@sqrt(dx * dx + dz * dz), 1);
            // A point on the planet's near side: planet bases go on the
            // planet clicked (PlanetMiningBaseClass).
            const off = pr * 0.5;
            const site: [3]f32 = .{ planet.position[0] + dx / d * off, home[1], planet.position[2] + dz / d * off };
            if (pickBuild(w, table, c, team, isOrbital)) |item| {
                w.orderConstruct(table, c.id, item, site) catch {};
                constructor = null;
            }
        }
    };
    // 3. Freighters, 4. warships: keep builders busy.
    for (w.entities.items) |*e| {
        if (e.team != team or !e.alive or e.special_forces or !e.complete() or e.movement.canMove()) continue;
        const t = e.object_type orelse continue;
        if (t.build_items.len == 0 or e.queueLen() > 0) continue;
        if (miners < 3 * mining) {
            if (pickBuild(w, table, e, team, isMiner)) |item| {
                if (w.queueBuild(table, e.id, item)) |_| {
                    miners += 1;
                    continue;
                } else |_| {}
            }
        }
        if (t.kind == .shipyard) {
            const n = t.build_items.len;
            for (0..n) |k| {
                const item = t.build_items[(st.next_item + k) % n];
                const it = table.get(item) catch continue;
                if (it.kind != .ship or it.weapons.len == 0 or it.miner != null or it.build_items.len > 0) continue;
                if (w.queueBuild(table, e.id, item)) |_| {
                    st.next_item +%= @intCast(k + 1);
                    break;
                } else |_| {}
            }
        }
    }
    attack(w, st, team, home);
}

/// 5. Attack with a full wave (sizes and whether to attack at all from
/// the plan, if any).
fn attack(w: *World, st: *State, team: i32, home: [3]f32) void {
    var min_wave: u32 = 4;
    var max_wave: u32 = 15;
    if (st.plan) |plan| {
        if (plan.int("MAX_EXEC_ATTACK_BASE", 1) <= 0 and plan.int("MAX_EXEC_ATTACK", 1) <= 0) return;
        min_wave = @intCast(std.math.clamp(plan.int("min_attack_force", 4), 1, 100));
        max_wave = @intCast(std.math.clamp(plan.int("max_attack_force", 15), min_wave, 100));
    }
    st.wave = std.math.clamp(st.wave, min_wave, max_wave);
    var idle: usize = 0;
    for (w.entities.items) |*e| {
        if (e.team == team and !e.special_forces and isWarship(e) and e.attack == null and e.goal == null) idle += 1;
    }
    if (idle >= st.wave) {
        const target = nearestEnemy(w, team, home) orelse return;
        for (w.entities.items) |*e| {
            if (e.team == team and !e.special_forces and isWarship(e) and e.attack == null and e.goal == null) w.orderAttack(e.id, target);
        }
        st.wave = @min(st.wave + 2, max_wave);
    }
}

// ------------------------------------------------------------ instant action

/// A team's strength for choosing strategies: the maximum hull of its
/// ships and stations added up, as AI::Compute_Basic_AI_Statistics
/// (0x44b920) keeps it in strength_team_N (the same sum the mission
/// host keeps). We used to add up build costs, which ranks a team by
/// what it spent instead of what it fields and sent medium and hard
/// players back to defending far more often than the original.
fn strength(w: *const World, team: usize) f32 {
    var s: f32 = 0;
    for (w.entities.items) |*e| {
        if (!e.alive or e.team != @as(i32, @intCast(team))) continue;
        const t = e.object_type orelse continue;
        if (t.kind != .ship and !types.isStation(t.kind)) continue;
        s += e.maxHull();
    }
    return s;
}

/// AI::Load_Build_List_For_Multi_Player_AI (0x44bb60): "<race>" and the
/// list for the strategy: the endgame list in the endgame; on hard the
/// defensive or offensive list while defending or attacking; otherwise
/// the instant action list.
fn buildListName(buf: []u8, st: *const State) []const u8 {
    const suffix = if (st.strategy == .endgame) "_endgame_list" else if (st.tough) "_offensive_list" else if (st.difficulty == 5 and st.strategy == .defensive) "_defensive_list" else if (st.difficulty == 5 and st.strategy == .aggressive) "_offensive_list" else "_instant_action_build_list";
    return std.fmt.bufPrint(buf, "{s}{s}", .{ race_names[@min(st.race, race_names.len - 1)], suffix }) catch "";
}

/// The strategy AIP for the strategy and difficulty.
fn strategyName(st: *const State) []const u8 {
    if (st.difficulty == 3) return "a2_aggressive";
    if (st.tough) return "a2_hard_aggressive";
    const hard = st.difficulty == 5;
    return switch (st.strategy) {
        .endgame => "a2_very_aggressive",
        .aggressive => if (hard) "a2_hard_aggressive" else "a2_aggressive",
        .defensive => if (hard) "a2_hard_defensive" else "a2_defensive",
        .exploration, .none => if (hard) "a2_hard_exploration" else "a2_exploration",
    };
}

/// AI::Choose_AIP_For_Each_Multi_Player_AI's choice for one team: after
/// 2400 s the endgame (not on easy); else on medium and hard, by strength
/// against the average of the teams in play: above 0.9 of it aggressive,
/// above 0.65 defensive, else exploring. Easy keeps a2_aggressive.
fn chooseStrategy(w: *const World, st: *State, team: usize) void {
    if (st.difficulty == 3) {
        st.strategy = .aggressive;
        return;
    }
    const secs = @as(f32, @floatFromInt(w.tick)) * world_mod.dt;
    if (secs > 2400) {
        st.strategy = .endgame;
        return;
    }
    var total: f32 = 0;
    var n: f32 = 0;
    for (1..economy.max_teams) |t| if (w.active[t]) {
        const s = strength(w, t);
        if (s > 0) {
            total += s;
            n += 1;
        }
    };
    if (n == 0) return;
    const avg = total / n;
    const s = strength(w, team);
    const next: Strategy = if (s > avg * 0.9) .aggressive else if (s > avg * 0.65) .defensive else .exploration;
    if (next == .defensive or next == .exploration) {
        if (next != st.strategy) {
            // Choose_AIP: switching in records the strength and stops
            // acting tough.
            st.entry_strength = s;
            st.tough = false;
        } else if (st.difficulty == 5) {
            actTough(st, s);
            if (st.strategy == .none) return;
        }
    } else st.tough = false;
    st.strategy = next;
}

/// AI::ActToughIfLeftAloneToRebuild (0x44c230), for a hard team staying
/// defensive or exploring: once its strength is over 1.4 x what it had
/// when it switched, it acts tough (the offensive build list and
/// a2_hard_aggressive); it stops when the strength falls below that
/// starting strength or below its best since / 1.4, and the strategy is
/// chosen afresh (AI +0xc0 = 0).
fn actTough(st: *State, s: f32) void {
    if (st.tough) {
        st.peak_strength = @max(st.peak_strength, s);
        if (s < st.entry_strength or s * 1.4 < st.peak_strength) {
            st.tough = false;
            st.strategy = .none;
        }
    } else if (s > st.entry_strength * 1.4) {
        st.tough = true;
        st.peak_strength = s;
    }
}

/// Whether a computer player is due to attack with everything it has
/// (Choose_AIP_For_Each_Multi_Player_AI, 0x44bf21): after 600 s below
/// 0.2 of the average strength, after 1200 s below 0.65 of it, after 1800 s
/// always; more than 420 s apart.
fn attackAllDue(w: *const World, team: usize) bool {
    const secs = @as(f32, @floatFromInt(w.tick)) * world_mod.dt;
    if (secs <= 600) return false;
    const gap: u64 = @intFromFloat(420 / world_mod.dt);
    if (w.gang_tick[team] != 0 and w.tick - w.gang_tick[team] <= gap) return false;
    const own = strength(w, team);
    if (own <= 0) return false;
    if (secs > 1800) return true;
    var total: f32 = 0;
    var n: f32 = 0;
    for (1..economy.max_teams) |t| if (w.active[t]) {
        const s = strength(w, t);
        if (s > 0) {
            total += s;
            n += 1;
        }
    };
    if (n == 0) return false;
    const avg = total / n;
    return (secs > 1200 and own <= avg * 0.65) or own <= avg * 0.2;
}

/// AI::TeamAttackAll (0x44d8b0): `team` sends each of its own warships at
/// a random enemy craft it sees (a station also when it is on explored
/// ground); with none, to the cell with the most enemy starbases. Its
/// derelicts, and ships whose engines or life support are down, are blown
/// up. Stations, builders, freighters and cargo ships take no part.
fn teamAttackAll(w: *World, team: usize) void {
    const own: i32 = @intCast(team);
    const map: ?*const strategic.Map = w.strategic[team];
    var foes: std.ArrayList(u32) = .empty;
    defer foes.deinit(w.gpa);
    for (w.entities.items) |*e| {
        if (!e.alive or e.team < 1 or e.team == own or e.team >= economy.max_teams) continue;
        if (w.allied[team][@intCast(e.team)] or !e.targetable()) continue;
        const t = e.object_type orelse continue;
        const station = types.isStation(t.kind);
        if (t.kind != .ship and !station) continue;
        const known = station and if (map) |m| m.explored[m.cellClamped(e.position)] != 0 else false;
        if (e.seenBy(own) or known) foes.append(w.gpa, e.id) catch return;
    }
    for (w.entities.items) |*e| {
        if (!e.alive or e.team != own or !e.complete()) continue;
        const t = e.object_type orelse continue;
        if (t.kind != .ship or t.miner != null or t.cargo_ship or t.bees != null or t.build_items.len > 0) continue;
        if (e.crewless() or e.disabled(.engines) or e.disabled(.life_support)) {
            w.destroy(e);
            continue;
        }
        // (The original sends unarmed ships too.)
        if (!isWarship(e)) continue;
        if (foes.items.len > 0) {
            w.orderAttack(e.id, foes.items[w.rng.random().uintLessThan(usize, foes.items.len)]);
        } else if (map) |m| if (m.enemy_base_count > 0) {
            w.order(e.id, m.centre(m.enemy_base_cell[0] * m.cols + m.enemy_base_cell[1], e.position[1]));
        };
    }
}

fn homeOf(w: *const World, team: i32) ?[3]f32 {
    var any: ?[3]f32 = null;
    for (w.entities.items) |*e| {
        if (e.team != team or !e.alive) continue;
        const t = e.object_type orelse continue;
        if (t.kind == .starbase) return e.position;
        if (any == null and t.build_items.len > 0) any = e.position;
    }
    return any;
}

fn instantAction(w: *World, table: *types.Table, st: *State, team: i32, home: [3]f32, lib: *const aip.Library) void {
    _ = home;
    const ti: usize = @intCast(team);
    chooseStrategy(w, st, ti);
    if (attackAllDue(w, ti)) {
        w.gang_tick[ti] = w.tick;
        teamAttackAll(w, ti);
    }
    const plan = lib.get(strategyName(st));
    var nb: [64]u8 = undefined;
    var list_name: []const u8 = buildListName(&nb, st);
    var list = lib.get(list_name);
    if (list == null) {
        list_name = std.fmt.bufPrint(&nb, "{s}_instant_action_build_list", .{race_names[@min(st.race, race_names.len - 1)]}) catch "";
        list = lib.get(list_name);
    }
    const due = st.map_due;
    const map = strategicMap(w, st, @intCast(team), plan, lib.get("newdefault"));
    const params = aigoals.Params.load(plan, lib.get("newdefault"));
    // The scheduler runs with the maps, once a strategy period, and the
    // strike forces take their goals after it (AI_Team::Process_Team_AI).
    if (map) |m| if (st.map_due != due or w.scheduler[@intCast(team)] == null) {
        schedule(w, @intCast(team), m, params);
        strikeForces(w, team);
    };
    joinStrikeForces(w, team, params);
    if (map) |m| distressCalls(w, st, team, m);
    st.last_think = w.tick;
    runFleets(w, team, params.scoutRandomlyRatio);
    if (list) |l| {
        aibuild.update(w, table, &st.building, team, l.build_list, list_name, plan, map, st.style, aibuild.Tactics.forPlayer(st.style, st.difficulty, st.tactics));
        st.tech_level = st.building.tech_level;
    }
    // Idle freighters and collectors go back to work.
    for (w.entities.items) |*e| {
        if (e.team == team and e.alive and e.complete() and e.mine_state == .off and e.goal == null and e.object_type.?.miner != null) w.orderMine(e.id, null);
    }
}

/// CraftProcess::Stop (0x4341f0): a computer player's colony ship with
/// nothing to do gives itself the colonise order (AiCommand 0x26) with
/// no planet, and ColonyShipProcess::mGetPlanetToColonize (0x42d660)
/// picks one: a planet it may colonise, preferring those where the
/// team's threat map is at most 1, nearest (flat) first. (The original
/// also weighs other teams' planets behind a flag not worked out; we
/// take only free ones, as canColonize does.)
fn colonizeWhenIdle(w: *World, team: i32) void {
    if (team < 0 or team >= w.ai.len or w.ai[@intCast(team)] == null) return;
    const map = if (team >= 0 and team < w.strategic.len) w.strategic[@intCast(team)] else null;
    for (w.entities.items) |*e| {
        if (e.team != team or !e.alive or !e.complete() or e.special_forces) continue;
        const t = e.object_type orelse continue;
        if (!t.colony_ship or e.duty != .none or e.goal != null or e.attack != null) continue;
        var best: ?u32 = null;
        var best_safe = false;
        var best_d: f32 = std.math.inf(f32);
        for (w.entities.items) |*p| {
            const pt = p.object_type orelse continue;
            if (pt.kind != .planet or p.colonized_by == team or !w.canColonize(e, p)) continue;
            const dx = p.position[0] - e.position[0];
            const dz = p.position[2] - e.position[2];
            const d = @sqrt(dx * dx + dz * dz);
            const safe = if (map) |m| m.threatAt(p.position) <= 1 else true;
            if (safe != best_safe and !safe) continue;
            if (safe == best_safe and d >= best_d) continue;
            best = p.id;
            best_safe = safe;
            best_d = d;
        }
        if (best) |pid| w.orderColonize(e.id, pid);
    }
}

fn schedulerOf(w: *World, team: usize) ?*aigoals.Scheduler {
    if (w.scheduler[team] == null) {
        const s = w.gpa.create(aigoals.Scheduler) catch return null;
        s.* = .{ .gpa = w.gpa };
        w.scheduler[team] = s;
    }
    return w.scheduler[team];
}

/// Runs the scheduler and sends the ships of the goals it executed.
fn schedule(w: *World, team: usize, m: *strategic.Map, p: aigoals.Params) void {
    if (schedulerOf(w, team) == null) return;
    var arena = std.heap.ArenaAllocator.init(w.gpa);
    defer arena.deinit();
    var orders: std.ArrayList(aigoals.Order) = .empty;
    aigoals.update(w.scheduler[team].?, w, m, @intCast(team), p, &orders, arena.allocator()) catch return;
    for (orders.items) |o| sendFleet(w, @intCast(team), o);
}

/// STGoal::Execute_Task: the goal's ships form a new fleet of the goal's
/// type (each ship leaves its old fleet), or escort the craft.
fn sendFleet(w: *World, team: i32, o: aigoals.Order) void {
    const s = w.scheduler[@intCast(team)] orelse return;
    for (s.fleets.items) |*f| {
        var i: usize = 0;
        while (i < f.ships.items.len) {
            if (std.mem.indexOfScalar(u32, o.ships, f.ships.items[i]) != null) {
                _ = f.ships.orderedRemove(i);
            } else i += 1;
        }
    }
    const kind: aifleets.Kind = switch (o.kind) {
        .attack_base => .siege,
        .attack => .attack,
        .defend, .resource => .defend,
        .explore => .explore,
        .escort, .scripted => {
            for (o.ships) |id| w.orderGuard(id, o.target);
            return;
        },
    };
    // The goal's target: the nearest enemy starbase in the cell
    // (AttackBaseGoal::Find_Attack_Target).
    var target: u32 = 0;
    if (kind == .siege) {
        var best: f32 = std.math.inf(f32);
        for (w.entities.items) |*e| {
            if (!e.alive or e.team == team or e.team <= 0) continue;
            const t = e.object_type orelse continue;
            if (t.kind != .starbase) continue;
            const r = strategic.resolution;
            if (@abs(e.position[0] - o.pos[0]) > r or @abs(e.position[2] - o.pos[2]) > r) continue;
            const d = World.distance(e.position, o.pos);
            if (d < best) {
                best = d;
                target = e.id;
            }
        }
    }
    var f: aifleets.Fleet = .{ .kind = kind, .dest = aifleets.onMap(w, o.pos), .target = target };
    f.ships.appendSlice(w.gpa, o.ships) catch return;
    aifleets.start(w, &f, team);
    s.fleets.append(w.gpa, f) catch f.deinit(w.gpa);
}

/// AIFleet::ProcessAIForAllFleets: empty fleets go; the rest run their
/// stages. Where the team's crafts are is explored
/// (CraftProcess::Do_Timestep).
fn runFleets(w: *World, team: i32, scout_random: f64) void {
    const s = w.scheduler[@intCast(team)] orelse return;
    const m = w.strategic[@intCast(team)] orelse return;
    for (w.entities.items) |*e| if (e.alive and e.team == team) m.markExplored(e.position);
    var i: usize = 0;
    while (i < s.fleets.items.len) {
        const f = &s.fleets.items[i];
        aifleets.process(w, m, f, team, scout_random);
        if (f.ships.items.len == 0) {
            f.deinit(w.gpa);
            _ = s.fleets.swapRemove(i);
        } else i += 1;
    }
}

/// The largest strike force (AIStrikeForceFleet::sk_MAX_STRIKE_FORCE_SIZE).
const max_strike_force = 16;

/// CraftProcess::Init (0x42f780) for the team's new crafts, once each: a
/// scout is kept apart one time in `patrol_one_in_n`; any other craft
/// joins a strike force with the chance `fleetAIRatio`
/// (AddShipToStrikeForceSystem 0x443ac0: not non-combat crafts, stations,
/// starbases or the mothership; a strike force has room for 16, else a
/// new one is made). A ship joining a strike force under way goes to it.
/// Strike force ships are special forces: the scheduler leaves them out.
fn joinStrikeForces(w: *World, team: i32, p: aigoals.Params) void {
    const s = schedulerOf(w, @intCast(team)) orelse return;
    for (w.entities.items) |*e| {
        if (e.team != team or !e.alive or !e.complete()) continue;
        const t = e.object_type orelse continue;
        if (e.ai_rolled) {
            // The fleets are not saved: after a load the strike force
            // ships (special forces) gather again.
            if (!e.special_forces or inStrikeForce(s, e.id)) continue;
        } else {
            e.ai_rolled = true;
            var patrol = false;
            if (t.scout and p.patrol_one_in_n > 0) patrol = w.rng.random().uintLessThan(u32, @intCast(p.patrol_one_in_n)) == 0;
            if (p.fleetAIRatio <= 0 or w.rng.random().float(f64) >= p.fleetAIRatio or patrol) continue;
            if (!isWarship(e) or e.special_forces or t.kind == .starbase or std.ascii.startsWithIgnoreCase(t.odf, "8472_mothership")) continue;
        }
        var fleet: ?*aifleets.Fleet = null;
        for (s.fleets.items) |*f| if (f.strike and f.ships.items.len < max_strike_force) {
            fleet = f;
            break;
        };
        if (fleet == null) {
            s.fleets.append(w.gpa, .{ .kind = .attack, .dest = e.position, .strike = true }) catch return;
            fleet = &s.fleets.items[s.fleets.items.len - 1];
        }
        const f = fleet.?;
        for (s.fleets.items) |*o| if (o != f) {
            if (std.mem.indexOfScalar(u32, o.ships.items, e.id)) |i| _ = o.ships.orderedRemove(i);
        };
        f.ships.append(w.gpa, e.id) catch return;
        e.special_forces = true;
        if (f.strike_busy) w.order(e.id, f.dest);
    }
}

fn inStrikeForce(s: *const aigoals.Scheduler, id: u32) bool {
    for (s.fleets.items) |*f| if (f.strike and std.mem.indexOfScalar(u32, f.ships.items, id) != null) return true;
    return false;
}

/// AIStrikeForceFleet::ProcessAIForStrikeForceFleets (0x443770): of the
/// 20 goals of highest priority, the attack goals (attack base, attack)
/// in turn take the strike forces that are idle, or busy on a goal whose
/// priority is under 0.8 of this one's, until the forces' strength passes
/// the goal's need (its defense); then the next attack goal.
fn strikeForces(w: *World, team: i32) void {
    const s = w.scheduler[@intCast(team)] orelse return;
    var order: [20]usize = undefined;
    var n: usize = 0;
    // Get_Top_Goals: the 20 best goals.
    for (s.goals.items, 0..) |g, i| {
        if (g.priority == aigoals.bad_utility or g.complete) continue;
        var k = n;
        while (k > 0 and s.goals.items[order[k - 1]].priority < g.priority) : (k -= 1) {
            if (k < order.len) order[k] = order[k - 1];
        }
        if (k < order.len) {
            order[k] = i;
            if (n < order.len) n += 1;
        }
    }
    var gi: usize = 0;
    const nextAttack = struct {
        fn f(sc: *const aigoals.Scheduler, o: []const usize, from: *usize) ?*const aigoals.Goal {
            while (from.* < o.len) : (from.* += 1) {
                const g = &sc.goals.items[o[from.*]];
                if (g.kind == .attack_base or g.kind == .attack) return g;
            }
            return null;
        }
    }.f;
    var goal = nextAttack(s, order[0..n], &gi) orelse return;
    var have: f32 = 0;
    for (s.fleets.items) |*f| {
        if (!f.strike or f.ships.items.len == 0) continue;
        const raw: f32 = @floatFromInt(goal.priority);
        if (!f.strike_busy or raw * 0.8 > f.strike_priority) {
            aifleets.strikeAt(w, f, goal.pos, raw);
            have += aifleets.strength(w, f, team);
        }
        if (have > goal.need.defense) {
            gi += 1;
            goal = nextAttack(s, order[0..n], &gi) orelse return;
            have = 0;
        }
    }
}

/// AI::Send_Distress_Call (0x44d1f0), for each of the team's crafts hit
/// since the last round by an enemy craft. Medium and hard computer
/// players only. A cell calls at most once in 10 s. A station's call
/// recomputes the strategy at once. The team's crafts within 1600
/// (twice the strategic cell) that are free (not stations, constructors,
/// freighters or cargo ships, not special forces, not busy) attack the
/// attacker, and unless the craft was scouting, the idle strike forces
/// head for it (SendStrikeForcesToDistressCall 0x443a50).
fn distressCalls(w: *World, st: *State, team: i32, m: *strategic.Map) void {
    if (st.difficulty < 4) return;
    const now = @as(f32, @floatFromInt(w.tick)) * world_mod.dt;
    const radius = 2 * strategic.resolution;
    var i: usize = 0;
    while (i < w.entities.items.len) : (i += 1) {
        const v = &w.entities.items[i];
        if (v.team != team or !v.alive or v.last_hit_tick <= st.last_think) continue;
        const vt = v.object_type orelse continue;
        if (vt.kind != .ship and !types.isStation(vt.kind)) continue;
        const a = w.getConst(v.last_attacker) orelse continue;
        if (!a.alive or a.team == team or a.object_type == null or a.crewless()) continue;
        const attacker = a.id;
        const c = m.cell(v.position) orelse continue;
        if (now - m.distress[c] <= 10) continue;
        m.distress[c] = now;
        if (types.isStation(vt.kind)) st.map_due = w.tick;
        const at = v.position;
        const scouting = v.duty == .scout;
        for (w.entities.items) |*o| {
            if (o.team != team or !o.alive or o.special_forces or o.id == v.id) continue;
            const ot = o.object_type orelse continue;
            if (ot.kind != .ship or ot.miner != null or ot.build_items.len > 0 or ot.cargo_ship) continue;
            if (@abs(o.position[0] - at[0]) > radius or @abs(o.position[2] - at[2]) > radius) continue;
            if (o.attack != null or (o.goal != null and !o.self_goal)) continue;
            w.orderAttack(o.id, attacker);
        }
        if (!scouting) {
            const s = w.scheduler[@intCast(team)] orelse continue;
            for (s.fleets.items) |*f| if (f.strike and !f.strike_busy) aifleets.strikeAt(w, f, at, std.math.floatMin(f32));
        }
    }
}

fn cost(e: *const Entity) f32 {
    const c = e.object_type.?.costs;
    return c.dilithium + c.metal + c.latinum + c.biomatter;
}

fn isExplorer(st: *const State, id: u32) bool {
    return std.mem.indexOfScalar(u32, &st.explorers, id) != null;
}

fn cellOf(w: *const World, p: [3]f32) ?u6 {
    const b = w.bounds orelse return null;
    const fx = (p[0] - b[0][0]) / @max(b[1][0] - b[0][0], 1);
    const fz = (p[2] - b[0][2]) / @max(b[1][2] - b[0][2], 1);
    if (fx < 0 or fx >= 1 or fz < 0 or fz >= 1) return null;
    return @intCast(@as(u32, @intFromFloat(fz * 8)) * 8 + @as(u32, @intFromFloat(fx * 8)));
}

fn markExplored(w: *const World, st: *State, p: [3]f32) void {
    if (cellOf(w, p)) |c| st.explored |= @as(u64, 1) << c;
}

/// The nearest cell centre not explored yet.
fn nextCell(w: *const World, st: *State, from: [3]f32) ?[3]f32 {
    const b = w.bounds orelse return null;
    var best: ?[3]f32 = null;
    var best_d: f32 = std.math.inf(f32);
    for (0..64) |c| {
        if (st.explored & (@as(u64, 1) << @intCast(c)) != 0) continue;
        const cx = b[0][0] + (@as(f32, @floatFromInt(c % 8)) + 0.5) / 8 * (b[1][0] - b[0][0]);
        const cz = b[0][2] + (@as(f32, @floatFromInt(c / 8)) + 0.5) / 8 * (b[1][2] - b[0][2]);
        const p: [3]f32 = .{ cx, from[1], cz };
        const d = World.distance(from, p);
        if (d < best_d) {
            best_d = d;
            best = p;
        }
    }
    if (best == null) st.explored = 0;
    return best;
}

/// The nearest enemy station, visible.
fn enemyBase(w: *World, team: i32, from: [3]f32) ?u32 {
    var best: ?u32 = null;
    var best_d: f32 = std.math.inf(f32);
    const me = Entity{ .id = 0, .odf = "", .label = "", .team = team, .position = from, .heading = 0, .movement = .{} };
    for (w.entities.items) |*e| {
        if (!e.targetable() or !e.visibleTo(team) or !w.hostile(&me, e)) continue;
        const t = e.object_type orelse continue;
        if (!types.isStation(t.kind)) continue;
        const d = World.distance(from, e.position);
        if (d < best_d) {
            best = e.id;
            best_d = d;
        }
    }
    return best;
}

/// Units of `odf` the team has, is building or has queued.
fn haveCount(w: *World, team: i32, odf_name: []const u8) usize {
    var n: usize = 0;
    for (w.entities.items) |*e| {
        if (e.team != team or !e.alive or e.special_forces) continue;
        if (std.ascii.eqlIgnoreCase(e.odf, odf_name)) n += 1;
        for (e.queue) |q| if (q) |t| {
            if (std.ascii.eqlIgnoreCase(t.odf, odf_name)) n += 1;
        };
        if (e.job) |j| if (j.station == null and std.ascii.eqlIgnoreCase(j.object_type.odf, odf_name)) {
            n += 1;
        };
    }
    return n;
}

fn canBuild(t: *const types.ObjectType, odf_name: []const u8) bool {
    for (t.build_items) |item| if (std.ascii.eqlIgnoreCase(item, odf_name)) return true;
    return false;
}

/// Where a station of base `n` goes: 0 = by the home base (spread around
/// it), n = by the n-th nearest dilithium moon.
fn stationSite(w: *World, home: [3]f32, base: i32, index: usize) [3]f32 {
    const a = @as(f32, @floatFromInt(index)) * 2.39996; // golden angle
    if (base <= 0) {
        const r: f32 = 550 + @as(f32, @floatFromInt(index % 4)) * 120;
        return .{ home[0] + fmath.sin(a) * r, home[1], home[2] + fmath.cos(a) * r };
    }
    const moon = nthMoon(w, home, @intCast(base)) orelse return .{ home[0] + fmath.sin(a) * 600, home[1], home[2] + fmath.cos(a) * 600 };
    const dx = home[0] - moon.position[0];
    const dz = home[2] - moon.position[2];
    const d = @max(@sqrt(dx * dx + dz * dz), 1);
    const side: f32 = @as(f32, @floatFromInt(index % 3)) * 160 - 160;
    return .{ moon.position[0] + dx / d * 450 - dz / d * side, home[1], moon.position[2] + dz / d * 450 + dx / d * side };
}

fn nthMoon(w: *World, from: [3]f32, n: usize) ?*Entity {
    var taken: [16]u32 = undefined;
    var count: usize = 0;
    var found: ?*Entity = null;
    while (count < @min(n, taken.len)) : (count += 1) {
        var best: ?*Entity = null;
        var best_d: f32 = std.math.inf(f32);
        for (w.entities.items) |*e| {
            const t = e.object_type orelse continue;
            const r = t.resource orelse continue;
            if (t.kind == .planet or r.amounts[@backingInt(types.Cargo.dilithium)] <= 0) continue;
            if (std.mem.indexOfScalar(u32, taken[0..count], e.id) != null) continue;
            const d = World.distance(from, e.position);
            if (d < best_d) {
                best = e;
                best_d = d;
            }
        }
        found = best orelse return found;
        taken[count] = found.?.id;
    }
    return found;
}

/// Builds the first items of the list the team does not have yet, in
/// order; waits (stops) when it cannot afford the next one.
fn followBuildList(w: *World, table: *types.Table, team: i32, list: []const aip.BuildItem, home: [3]f32) void {
    // The placement grid, made when a station is to be placed.
    var grid: ?world_mod.placement.Grid = null;
    defer if (grid) |*g| g.deinit();
    for (list, 0..) |item, i| {
        // Wanted so far: this element and the same type earlier.
        var wanted: f32 = 0;
        for (list[0 .. i + 1]) |prev| if (std.ascii.eqlIgnoreCase(prev.odf, item.odf)) {
            wanted += prev.count;
        };
        if (@as(f32, @floatFromInt(haveCount(w, team, item.odf))) >= @ceil(wanted - 0.001)) continue;
        const t = table.get(item.odf) catch continue;
        if (t.missing or !w.techAllows(team, item.odf)) continue;
        if (!w.teams[@intCast(team)].covers(w.teamCost(team, t))) return;
        const station = !t.movement.canMove() and t.kind != .ship;
        for (w.entities.items) |*e| {
            if (e.team != team or !e.alive or e.special_forces or !e.complete()) continue;
            const bt = e.object_type orelse continue;
            if (!canBuild(bt, item.odf)) continue;
            // Species 8472: the mothership and the embryos build where
            // they are (an embryo becomes what it builds).
            if (World.buildsInPlace(bt)) {
                if (e.queueLen() > 0) continue;
                _ = w.queueBuild(table, e.id, item.odf) catch continue;
            } else if (station) {
                if (!e.movement.canMove() or e.job != null) continue;
                const site = if (t.planet_base) planetBaseClick(w, home) orelse return else blk: {
                    // The first of the candidate spots where the station
                    // fits (GameObjectClass::CanPlaceHere).
                    if (grid == null) grid = w.placementGrid(w.gpa) catch null;
                    const g = if (grid) |*x| x else break :blk stationSite(w, home, item.base, i);
                    for (0..32) |k| {
                        const c = stationSite(w, home, item.base, i + k * 7);
                        if (w.canPlace(g, t, c, e.id)) break :blk c;
                    }
                    continue;
                };
                w.orderConstruct(table, e.id, item.odf, site) catch continue;
            } else {
                if (e.movement.canMove() or e.queueLen() > 0) continue;
                _ = w.queueBuild(table, e.id, item.odf) catch continue;
            }
            break;
        }
    }
}

fn isShipyard(t: *const types.ObjectType) bool {
    return t.kind == .shipyard;
}

fn isConstructor(t: *const types.ObjectType) bool {
    return t.kind == .ship and t.build_items.len > 0 and t.movement.canMove();
}

/// Where to click to put a planet base on the nearest planet with metal:
/// half way in from its edge on the side facing `home`.
fn planetBaseClick(w: *World, home: [3]f32) ?[3]f32 {
    const planet = nearestMetalPlanet(w, home) orelse return null;
    const pr = planet.object_type.?.radius;
    const dx = home[0] - planet.position[0];
    const dz = home[2] - planet.position[2];
    const d = @max(@sqrt(dx * dx + dz * dz), 1);
    return .{ planet.position[0] + dx / d * pr * 0.5, planet.position[1], planet.position[2] + dz / d * pr * 0.5 };
}

fn isOrbital(t: *const types.ObjectType) bool {
    return t.orbital_multiplier > 0;
}

fn nearestMetalPlanet(w: *World, from: [3]f32) ?*Entity {
    var best: ?*Entity = null;
    var best_d: f32 = std.math.inf(f32);
    for (w.entities.items) |*e| {
        const t = e.object_type orelse continue;
        const r = t.resource orelse continue;
        if (t.kind != .planet or r.amounts[@backingInt(types.Cargo.metal)] <= 0) continue;
        // One base per planet.
        if (w.planetBaseSite(e.position, from)) |ps| if (ps.planet == e.id and !ps.ok) continue;
        const d = World.distance(from, e.position);
        if (d < best_d) {
            best = e;
            best_d = d;
        }
    }
    return best;
}

fn isMiner(t: *const types.ObjectType) bool {
    return t.miner != null;
}

/// The first item of `builder` matching `pred` that the team may build
/// and can afford.
fn pickBuild(w: *World, table: *types.Table, builder: *const Entity, team: i32, comptime pred: fn (*const types.ObjectType) bool) ?[]const u8 {
    const t = builder.object_type orelse return null;
    const res = w.teams[@intCast(team)];
    for (t.build_items) |item| {
        const it = table.get(item) catch continue;
        if (it.missing or !pred(it)) continue;
        if (!w.techAllows(team, item)) continue;
        if (!res.covers(World.costOfPub(it))) continue;
        return item;
    }
    return null;
}

fn nearestMoon(w: *World, from: [3]f32) ?*Entity {
    var best: ?*Entity = null;
    var best_d: f32 = std.math.inf(f32);
    for (w.entities.items) |*e| {
        const t = e.object_type orelse continue;
        const r = t.resource orelse continue;
        if (t.kind == .planet or r.amounts[@backingInt(types.Cargo.dilithium)] <= 0) continue;
        const d = World.distance(from, e.position);
        if (d < best_d) {
            best = e;
            best_d = d;
        }
    }
    return best;
}

/// Nearest enemy (stations count double distance less: they are worth
/// more), visible and targetable.
fn nearestEnemy(w: *World, team: i32, from: [3]f32) ?u32 {
    var best: ?u32 = null;
    var best_d: f32 = std.math.inf(f32);
    const me = Entity{ .id = 0, .odf = "", .label = "", .team = team, .position = from, .heading = 0, .movement = .{} };
    for (w.entities.items) |*e| {
        if (!e.targetable() or !e.visibleTo(team) or !w.hostile(&me, e)) continue;
        const t = e.object_type orelse continue;
        var d = World.distance(from, e.position);
        if (types.isStation(t.kind)) d *= 0.5;
        if (d < best_d) {
            best = e.id;
            best_d = d;
        }
    }
    return best;
}

const testing = std.testing;
const odf = @import("../formats/odf.zig");

test "ai: rebuilds a construction ship, then attacks with a wave" {
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    const gun: types.Weapon = .{ .odf = "gun", .range = 400, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 5, .speed = 1e6 } };
    const guns = [_]types.Weapon{gun};
    const yard_items = [_][]const u8{"war"};
    const base_items = [_][]const u8{"con"};
    const con: types.ObjectType = .{ .odf = "con", .kind = .ship, .max_health = 100, .build_time = 1, .build_items = &.{"yard"}, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const war: types.ObjectType = .{ .odf = "war", .kind = .ship, .max_health = 100, .build_time = 1, .weapons = &guns, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const yard: types.ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 500, .build_items = &yard_items };
    const base: types.ObjectType = .{ .odf = "base", .kind = .starbase, .max_health = 500, .build_items = &base_items };
    for ([_]*const types.ObjectType{ &con, &war, &yard, &base }) |t| try table.map.put(table.arena.allocator(), t.odf, @constCast(t));

    var w = World.init(testing.allocator, 9);
    defer w.deinit();
    w.table = &table;
    w.setStartingResources(.{ .dilithium = 10000 });
    _ = try w.spawn(world_mod.makeEntity(&base, 1, .{ 0, 0, 0 }, 0, "b"));
    _ = try w.spawn(world_mod.makeEntity(&yard, 1, .{ 600, 0, 0 }, 0, "y"));
    const enemy = try w.spawn(world_mod.makeEntity(&base, 2, .{ 3000, 0, 0 }, 0, "e"));
    w.ai[1] = .{};
    var ticks: usize = 0;
    var saw_constructor = false;
    while (ticks < 3000 and w.get(enemy).?.alive) : (ticks += 1) {
        w.step();
        for (w.entities.items) |e| saw_constructor = saw_constructor or std.mem.eql(u8, e.odf, "con");
    }
    try testing.expect(saw_constructor);
    try testing.expect(!w.get(enemy).?.alive);
}

test "ai: an attack with everything goes at random visible enemies, not at one team" {
    const gun: types.Weapon = .{ .odf = "gun", .range = 400, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 1, .speed = 1e6 } };
    const guns = [_]types.Weapon{gun};
    const war: types.ObjectType = .{ .odf = "war", .kind = .ship, .max_health = 100, .weapons = &guns, .costs = .{ .crew = 10 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 9);
    defer w.deinit();
    // Teams 1 to 3 on their own; team 4 allied with team 2.
    w.setAlliances(&.{ 0, 1, 2, 3, 2, 105, 106, 107, 108 });
    for (1..5) |t| w.active[t] = true;
    var own: [40]u32 = undefined;
    for (&own) |*id| id.* = try w.spawn(world_mod.makeEntity(&war, 2, .{ 0, 0, 0 }, 0, "own"));
    const human = try w.spawn(world_mod.makeEntity(&war, 1, .{ 3000, 0, 0 }, 0, "a"));
    const other = try w.spawn(world_mod.makeEntity(&war, 3, .{ 3000, 0, 500 }, 0, "b"));
    const friend = try w.spawn(world_mod.makeEntity(&war, 4, .{ 3000, 0, 900 }, 0, "c"));
    const unseen = try w.spawn(world_mod.makeEntity(&war, 3, .{ 9000, 0, 0 }, 0, "d"));
    for ([_]u32{ human, other, friend }) |id| w.get(id).?.seen = 1 << 2;
    w.get(unseen).?.seen = 0;
    // One with its engines down and a derelict: blown up.
    w.get(own[0]).?.offline = 1 << @backingInt(types.Subsystem.engines);
    w.get(own[1]).?.crew = 0;
    teamAttackAll(&w, 2);
    try testing.expect(!w.get(own[0]).?.alive);
    try testing.expect(!w.get(own[1]).?.alive);
    var at: [2]usize = .{ 0, 0 };
    for (own[2..]) |id| {
        const a = w.get(id).?.attack.?;
        try testing.expect(a == human or a == other);
        at[@intFromBool(a == other)] += 1;
    }
    try testing.expect(at[0] > 5 and at[1] > 5);
    // Nobody else moved.
    for ([_]u32{ human, other, friend, unseen }) |id| try testing.expect(w.get(id).?.attack == null);
}

test "ai: when an attack with everything is due" {
    const hull: types.ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100 };
    var w = World.init(testing.allocator, 9);
    defer w.deinit();
    for (1..3) |t| w.active[t] = true;
    // Team 1 has 1 ship and team 2 has 3: 0.5 and 1.5 of the average.
    for ([_]i32{ 1, 2, 2, 2 }) |t| _ = try w.spawn(world_mod.makeEntity(&hull, t, .{ 0, 0, 0 }, 0, "s"));
    const at = struct {
        fn f(x: *World, secs: f32) void {
            x.tick = @intFromFloat(secs / world_mod.dt);
        }
    }.f;
    at(&w, 1100);
    try testing.expect(!attackAllDue(&w, 1));
    at(&w, 1210);
    try testing.expect(attackAllDue(&w, 1));
    try testing.expect(!attackAllDue(&w, 2));
    at(&w, 1810);
    try testing.expect(attackAllDue(&w, 2));
    w.gang_tick[2] = w.tick;
    at(&w, 2200);
    try testing.expect(!attackAllDue(&w, 2));
    at(&w, 2240);
    try testing.expect(attackAllDue(&w, 2));
}

test "ai: follows an AIP build list in order, and can be told not to attack" {
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    const gun: types.Weapon = .{ .odf = "gun", .range = 400, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 5, .speed = 1e6 } };
    const guns = [_]types.Weapon{gun};
    const yard_items = [_][]const u8{ "scout", "war" };
    const scout: types.ObjectType = .{ .odf = "scout", .kind = .ship, .max_health = 50, .build_time = 1, .costs = .{ .dilithium = 100 }, .weapons = &guns, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const war: types.ObjectType = .{ .odf = "war", .kind = .ship, .max_health = 100, .build_time = 1, .costs = .{ .dilithium = 300 }, .weapons = &guns, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const yard: types.ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 500, .build_items = &yard_items };
    const base: types.ObjectType = .{ .odf = "base", .kind = .starbase, .max_health = 500 };
    for ([_]*const types.ObjectType{ &scout, &war, &yard, &base }) |t| try table.map.put(table.arena.allocator(), t.odf, @constCast(t));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var plan = try aip.parse(arena.allocator(),
        \\Build_List_Element list[2] = { "war", 2, "scout", 1, "war", 1 };
        \\int MAX_EXEC_ATTACK_BASE = 0;
        \\int MAX_EXEC_ATTACK = 0;
    );
    _ = &plan;
    var w = World.init(testing.allocator, 9);
    defer w.deinit();
    w.table = &table;
    w.setStartingResources(.{ .dilithium = 1000 });
    _ = try w.spawn(world_mod.makeEntity(&base, 1, .{ 0, 0, 0 }, 0, "b"));
    _ = try w.spawn(world_mod.makeEntity(&yard, 1, .{ 600, 0, 0 }, 0, "y"));
    _ = try w.spawn(world_mod.makeEntity(&base, 2, .{ 3000, 0, 0 }, 0, "e"));
    w.ai[1] = .{ .plan = &plan };
    for (0..1200) |_| w.step();
    // 2 war (600) + 1 scout (100) = 700 of 1000; the third war (300) also
    // fits: 1000 spent, in list order.
    try testing.expectEqual(@as(usize, 3), haveCount(&w, 1, "war"));
    try testing.expectEqual(@as(usize, 1), haveCount(&w, 1, "scout"));
    // No attacks: every warship is still idle at home.
    for (w.entities.items) |e| if (e.team == 1 and e.attack != null) return error.TestUnexpectedResult;
}

test "ai: a mission AIP without a build list builds nothing, so resources given to it pile up" {
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    const gun: types.Weapon = .{ .odf = "gun", .range = 400, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 5, .speed = 1e6 } };
    const guns = [_]types.Weapon{gun};
    const yard_items = [_][]const u8{"war"};
    const base_items = [_][]const u8{"con"};
    const con: types.ObjectType = .{ .odf = "con", .kind = .ship, .max_health = 100, .build_time = 1, .costs = .{ .dilithium = 100 }, .build_items = &.{"yard"}, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const war: types.ObjectType = .{ .odf = "war", .kind = .ship, .max_health = 100, .build_time = 1, .costs = .{ .dilithium = 300 }, .weapons = &guns, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const yard: types.ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 500, .build_items = &yard_items };
    const base: types.ObjectType = .{ .odf = "base", .kind = .starbase, .max_health = 500, .build_items = &base_items };
    for ([_]*const types.ObjectType{ &con, &war, &yard, &base }) |t| try table.map.put(table.arena.allocator(), t.odf, @constCast(t));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // As a2_fed02_fed2.aip: strategy settings only.
    var plan = try aip.parse(arena.allocator(),
        \\int MAX_EXEC_ATTACK_BASE = 0;
        \\int MAX_EXEC_ATTACK = 0;
        \\int MAX_EXEC_DEFEND = 20;
    );
    _ = &plan;
    var w = World.init(testing.allocator, 9);
    defer w.deinit();
    w.table = &table;
    w.setStartingResources(.{ .dilithium = 1500 });
    _ = try w.spawn(world_mod.makeEntity(&base, 1, .{ 0, 0, 0 }, 0, "b"));
    _ = try w.spawn(world_mod.makeEntity(&yard, 1, .{ 600, 0, 0 }, 0, "y"));
    _ = try w.spawn(world_mod.makeEntity(&base, 2, .{ 3000, 0, 0 }, 0, "e"));
    w.ai[1] = .{ .plan = &plan };
    for (0..600) |_| w.step();
    try testing.expectEqual(@as(usize, 0), haveCount(&w, 1, "con"));
    try testing.expectEqual(@as(usize, 0), haveCount(&w, 1, "war"));
    try testing.expectApproxEqAbs(@as(f32, 1500), w.teams[1].dilithium, 0.01);
}

test "ai: an idle colony ship colonises the nearest free planet it may" {
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.pop_levels = .{ 0, 300, 600, 900, 1200 };
    const planet: types.ObjectType = .{ .odf = "p", .kind = .planet, .max_health = 1, .radius = 200, .colonizable = true, .civ_level = 2 };
    const barren: types.ObjectType = .{ .odf = "b", .kind = .planet, .max_health = 1, .radius = 200 };
    const pods = [_]types.Special{.{ .odf = "pod", .effect_class = "ColonizerPod", .kind = .colonize, .range = 1000, .cooldown = 1, .need_target = true, .value = 120, .pod_orbit = 150 }};
    const colony: types.ObjectType = .{ .odf = "c", .kind = .ship, .max_health = 100, .colony_ship = true, .specials = &pods, .costs = .{ .crew = 100 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    _ = try w.spawn(world_mod.makeEntity(&barren, 0, .{ 1000, 0, 0 }, 0, "b"));
    const taken = try w.spawn(world_mod.makeEntity(&planet, 0, .{ -1500, 0, 0 }, 0, "t"));
    w.get(taken).?.colonized_by = 2;
    const far = try w.spawn(world_mod.makeEntity(&planet, 0, .{ 0, 0, 5000 }, 0, "f"));
    const near = try w.spawn(world_mod.makeEntity(&planet, 0, .{ 0, 0, -3000 }, 0, "n"));
    const c = try w.spawn(world_mod.makeEntity(&colony, 1, .{ 0, 0, 0 }, 0, "c"));
    _ = far;
    // Not a computer player's: it waits for orders.
    colonizeWhenIdle(&w, 1);
    try testing.expect(w.get(c).?.duty == .none);
    w.ai[1] = .{};
    colonizeWhenIdle(&w, 1);
    // Not the barren one, nor another team's colony: the nearest free one.
    try testing.expectEqual(world_mod.Duty.colonize, w.get(c).?.duty);
    try testing.expectEqual(near, w.get(c).?.duty_target);
}

test "instant action: build list and strategy files by difficulty" {
    var buf: [64]u8 = undefined;
    var st: State = .{ .difficulty = 5, .race = raceIndex("klingon"), .strategy = .aggressive };
    try testing.expectEqualStrings("klingon_offensive_list", buildListName(&buf, &st));
    try testing.expectEqualStrings("a2_hard_aggressive", strategyName(&st));
    st.difficulty = 4;
    try testing.expectEqualStrings("klingon_instant_action_build_list", buildListName(&buf, &st));
    try testing.expectEqualStrings("a2_aggressive", strategyName(&st));
    st.strategy = .defensive;
    try testing.expectEqualStrings("a2_defensive", strategyName(&st));
    st.strategy = .endgame;
    try testing.expectEqualStrings("klingon_endgame_list", buildListName(&buf, &st));
    try testing.expectEqualStrings("a2_very_aggressive", strategyName(&st));
    st.difficulty = 3;
    try testing.expectEqualStrings("a2_aggressive", strategyName(&st));
}

test "ai: strike forces take new warships, at most 16 each, and answer distress calls" {
    const gun: types.Weapon = .{ .odf = "gun", .range = 400, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 5, .speed = 1e6 } };
    const guns = [_]types.Weapon{gun};
    const war: types.ObjectType = .{ .odf = "war", .kind = .ship, .max_health = 100, .weapons = &guns, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const free: types.ObjectType = .{ .odf = "free", .kind = .ship, .max_health = 100, .miner = .{}, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    w.bounds = .{ .{ 0, -100, 0 }, .{ 8000, 100, 8000 } };
    w.ai[2] = .{ .difficulty = 5 };
    for (0..17) |i| _ = try w.spawn(world_mod.makeEntity(&war, 2, .{ 1000 + @as(f32, @floatFromInt(i)) * 10, 0, 1000 }, 0, "w"));
    const miner = try w.spawn(world_mod.makeEntity(&free, 2, .{ 900, 0, 900 }, 0, "f"));
    joinStrikeForces(&w, 2, .{ .fleetAIRatio = 1 });
    const s = w.scheduler[2].?;
    try testing.expectEqual(@as(usize, 2), s.fleets.items.len);
    try testing.expectEqual(@as(usize, 16), s.fleets.items[0].ships.items.len);
    try testing.expect(!w.get(miner).?.special_forces);
    // A hit on the freighter calls the idle strike forces to it.
    const m = try w.gpa.create(strategic.Map);
    m.* = try strategic.Map.init(w.gpa, w.bounds.?);
    w.strategic[2] = m;
    const enemy = try w.spawn(world_mod.makeEntity(&war, 1, .{ 5000, 0, 5000 }, 0, "e"));
    w.tick = 50;
    w.get(miner).?.last_hit_tick = 50;
    w.get(miner).?.last_attacker = enemy;
    distressCalls(&w, &w.ai[2].?, 2, m);
    try testing.expect(s.fleets.items[0].strike_busy);
    try testing.expectEqual(w.get(miner).?.position, s.fleets.items[0].dest);
}

test "a hard team left alone to rebuild acts tough, and stops when weakened" {
    var st: State = .{ .difficulty = 5, .race = raceIndex("klingon"), .strategy = .defensive, .entry_strength = 100 };
    actTough(&st, 130);
    try testing.expect(!st.tough);
    actTough(&st, 150);
    try testing.expect(st.tough);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("a2_hard_aggressive", strategyName(&st));
    try testing.expectEqualStrings("klingon_offensive_list", buildListName(&buf, &st));
    actTough(&st, 210);
    try testing.expectEqual(@as(f32, 210), st.peak_strength);
    // Below the best / 1.4: back to choosing.
    actTough(&st, 140);
    try testing.expect(!st.tough);
    try testing.expectEqual(Strategy.none, st.strategy);
}
