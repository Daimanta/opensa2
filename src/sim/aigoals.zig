//! A computer player's goals and scheduler, as the original's Scheduler
//! and STGoal classes (docs/re/ai.md, "Goals and scheduler").
//!
//! - Every cell of the goal grid (800 units) has five goals: attack base,
//!   attack, defend, explore and resource (AI_Team::Insert_Mapgrid_Goals
//!   0x420880). Every construction ship, freighter and cargo ship gets an
//!   escort goal (AI_Team::Add_Agent 0x41fbc0).
//! - Every other ship that is not a starbase is an agent. Agents start in
//!   squads of one.
//! - Each strategy period, Process_Goal_Changes recomputes each goal's
//!   priority and the force it needs, sorts each goal class by priority,
//!   and keeps the first MAX_EVAL_<type> live goals of each type
//!   (Prioritize_Goals 0x418ca0, Prune_Goals 0x418fd0).
//! - Sort_Matches (0x4183a0) frees every agent and scores each pairing of
//!   a squad with a kept goal. A pairing scores the average over the
//!   squad's agents of the goal's priority + 0.01 × (negative)
//!   `distance_from_goal_match_modifier` × the Manhattan distance + 1.
//! - Match_Resources (0x418400) walks the pairings, best first. It commits
//!   squads to goals; a type is limited to MAX_EXEC_<type> goals at once.
//!   A goal whose committed force meets what it needs (agents ≥ min force,
//!   Σ attackPower × maxHealth ≥ threat × `max_matching_force_ratio`) is
//!   executed: its ships are sent there. At the end, the undercommitted
//!   goal with the lowest priority lets its agents go
//!   (Free_Undercommitted_Goal 0x4194d0).

const std = @import("std");
const world_mod = @import("world.zig");
const World = world_mod.World;
const Entity = world_mod.Entity;
const types = @import("types.zig");
const aip = @import("aip.zig");
const strategic = world_mod.strategic;
pub const aifleets = @import("aifleets.zig");

pub const bad_utility: i32 = std.math.minInt(i32);

/// GOAL_TYPE.
pub const Kind = enum(u3) { scripted = 0, attack_base = 1, attack = 2, defend = 3, escort = 4, explore = 5, resource = 6 };
const kind_names = [_][]const u8{ "SCRIPTED", "ATTACK_BASE", "ATTACK", "DEFEND", "ESCORT", "EXPLORE", "RESOURCE" };

/// Squad_Strength: agents, attack, defense, value.
pub const Strength = struct {
    count: i32 = 0,
    attack: f32 = 0,
    defense: f32 = 0,
    value: f32 = 0,

    /// Squad_Strength::operator> (0x4162b0): any part larger.
    fn greater(a: Strength, b: Strength) bool {
        return a.count > b.count or a.attack > b.attack or a.defense > b.defense or a.value > b.value;
    }
};

pub const Goal = struct {
    kind: Kind,
    /// GOAL_CLASS: 1 attack, 2 defend/resource/escort, 3 explore.
    class: u2,
    pos: [3]f32,
    /// Escort goals: the craft to escort.
    target: u32 = 0,
    priority: i32 = bad_utility,
    complete: bool = false,
    need: Strength = .{},
    committed: Strength = .{},
    agents: std.ArrayList(u32) = .empty,
    /// +0x5e: executed this period; +0x5f: turned down (too many of its
    /// type at once).
    executing: bool = false,
    rejected: bool = false,
    /// Kept by Prune_Goals this period.
    evaluated: bool = false,
};

pub const Agent = struct {
    id: u32,
    used: bool = false,
    squad: u32,
};

/// A squad pairing with a goal (Plan) and its agents' scores.
const Plan = struct {
    goal: u32,
    squad: u32,
    value: i32,
};

pub const Params = struct {
    max_matching_force_ratio: f64 = 1.5,
    distance_from_goal_match_modifier: f64 = -0.01,
    distance_from_home_priority_modifier: i32 = 0,
    distance_from_enemy_priority_modifier: i32 = 0,
    perimeter_priority: i32 = 0,
    avoid_danger_priority_modifier: i32 = 0,
    attack_troops_priority: i32 = 1000,
    defend_priority: i32 = 50,
    attack_enemy_base_priority: i32 = 1500,
    intrinsic_value_bonus: i32 = 500,
    exploration_priority: i32 = 1000,
    explorationFailurePenalty: i32 = 0,
    escort_priority: i32 = 0,
    resource_priority: i32 = 600,
    threatModifier: f64 = 0,
    min_escort_force: i32 = 1,
    min_resource_force: i32 = 1,
    min_defense_force: i32 = 1,
    min_exploration_force: i32 = 1,
    min_attack_force: i32 = 1,
    /// CraftProcess::Scout: the chance an arrived scout picks a random
    /// point on the map instead of a nearby unexplored cell.
    scoutRandomlyRatio: f64 = 0,
    /// CraftProcess::Init: the chance a new craft joins a strike force
    /// (AIStrikeForceFleet::AddShipToStrikeForceSystem) ...
    fleetAIRatio: f64 = 0,
    /// ... unless it is one of the 1 in n scouts kept apart.
    patrol_one_in_n: i32 = 0,
    max_eval: [7]i32 = @splat(1000),
    max_exec: [7]i32 = @splat(1000),

    /// From the strategy, else `newdefault` (AIP::Load_AIP_File).
    pub fn load(plan: ?*const aip.Plan, dflt: ?*const aip.Plan) Params {
        var p: Params = .{};
        const get = struct {
            fn f(a: ?*const aip.Plan, b: ?*const aip.Plan, k: []const u8) ?f64 {
                if (a) |x| if (x.get(k)) |v| return v;
                if (b) |x| if (x.get(k)) |v| return v;
                return null;
            }
        }.f;
        const info = @typeInfo(Params).@"struct";
        inline for (info.field_names, info.field_types) |name, F| {
            if (F == i32) {
                if (get(plan, dflt, name)) |v| @field(p, name) = @intFromFloat(v);
            } else if (F == f64) {
                if (get(plan, dflt, name)) |v| @field(p, name) = v;
            }
        }
        var buf: [32]u8 = undefined;
        for (1..7) |k| {
            if (get(plan, dflt, std.fmt.bufPrint(&buf, "MAX_EVAL_{s}", .{kind_names[k]}) catch "")) |v| p.max_eval[k] = @intFromFloat(v);
            if (get(plan, dflt, std.fmt.bufPrint(&buf, "MAX_EXEC_{s}", .{kind_names[k]}) catch "")) |v| p.max_exec[k] = @intFromFloat(v);
        }
        return p;
    }
};

/// What a goal tells the fleets to do once executed.
pub const Order = struct {
    kind: Kind,
    /// The goal's target: the escorted craft.
    pos: [3]f32,
    target: u32,
    ships: []const u32,
};

pub const Scheduler = struct {
    gpa: std.mem.Allocator,
    goals: std.ArrayList(Goal) = .empty,
    agents: std.ArrayList(Agent) = .empty,
    /// Squads: lists of agent ids; empty ones are reused.
    squads: std.ArrayList(std.ArrayList(u32)) = .empty,
    plans: std.ArrayList(Plan) = .empty,
    next_squad_id: u32 = 0,
    grid_done: bool = false,
    fleets: std.ArrayList(aifleets.Fleet) = .empty,

    pub fn deinit(s: *Scheduler) void {
        for (s.fleets.items) |*f| f.deinit(s.gpa);
        s.fleets.deinit(s.gpa);
        for (s.goals.items) |*g| g.agents.deinit(s.gpa);
        s.goals.deinit(s.gpa);
        s.agents.deinit(s.gpa);
        for (s.squads.items) |*q| q.deinit(s.gpa);
        s.squads.deinit(s.gpa);
        s.plans.deinit(s.gpa);
    }

    fn newSquad(s: *Scheduler) !u32 {
        for (s.squads.items, 0..) |q, i| if (q.items.len == 0) return @intCast(i);
        try s.squads.append(s.gpa, .empty);
        return @intCast(s.squads.items.len - 1);
    }

    fn agentIndex(s: *const Scheduler, id: u32) ?usize {
        for (s.agents.items, 0..) |a, i| if (a.id == id) return i;
        return null;
    }
};

/// AI_Team::Add_Agent: what a craft becomes to the scheduler. Starbases
/// (`is_starbase`) take no part (the 8472 mothership is an agent, but
/// cannot bid: canBid); construction
/// ships, freighters and cargo ships (Entity flags 0x40, 0x80,
/// 0x80000000) are escorted; every other craft, stations included, is an
/// agent.
fn role(e: *const Entity) enum { none, agent, escorted } {
    const t = e.object_type orelse return .none;
    if (!e.alive or e.special_forces) return .none;
    if (t.kind == .starbase) return .none;
    if (t.kind == .planet or t.kind == .planet_shield) return .none;
    if (t.miner != null or t.cargo_ship or t.bees != null) return .escorted;
    return .agent;
}

/// STGoal::Pretest_Bid (0x415030): embryos (IsEvolver), mining stations
/// (flag 0x200000) and starbases (flag 0x400) cannot bid, nor crafts not
/// yet built or dying. The flags go by class label (`class_kind`), so
/// the 8472 mothership and transmuter, though ships, never go on a goal.
fn canBid(e: *const Entity) bool {
    const t = e.object_type orelse return false;
    if (!e.alive or !e.complete()) return false;
    if (t.evolver or t.kind == .mining or t.kind == .starbase) return false;
    if (t.class_kind == .mining or t.class_kind == .starbase) return false;
    // A computer player's colony ship orders itself to colonise the moment
    // it stops (CraftProcess::Stop 0x4341f0, command 0x26), so in the
    // original it is never free to join a fleet. Here the scheduler could
    // take it first, on whichever tick reaches its team, and send it off
    // exploring to die: never let it bid.
    if (t.colony_ship) return false;
    return true;
}

fn opensa2(w: *const World, team: i32) bool {
    if (team < 0 or team >= w.ai.len) return false;
    const a = w.ai[@intCast(team)] orelse return false;
    return a.style == .opensa2;
}

fn hasShipyard(w: *const World, team: i32) bool {
    for (w.entities.items) |*o| {
        if (!o.alive or o.team != team or !o.complete()) continue;
        const t = o.object_type orelse continue;
        if (t.kind == .shipyard) return true;
    }
    return false;
}

fn movingGoal(k: Kind) bool {
    return switch (k) {
        .attack_base, .attack, .explore, .escort => true,
        else => false,
    };
}

fn strengthOf(e: *const Entity) Strength {
    const t = e.object_type.?;
    return .{ .count = 1, .attack = 0, .defense = t.attack_power * t.max_health, .value = t.intrinsic_value };
}

/// Insert_Mapgrid_Goals: five goals at the centre of each goal cell.
fn insertGrid(s: *Scheduler, w: *const World) !void {
    const b = w.bounds orelse return;
    const res = strategic.resolution;
    const cols: usize = @intFromFloat(@ceil(@max(b[1][0] - b[0][0], 1) / res));
    const rows: usize = @intFromFloat(@ceil(@max(b[1][2] - b[0][2], 1) / res));
    const y = (b[0][1] + b[1][1]) * 0.5;
    for (0..rows) |r| for (0..cols) |c| {
        const pos: [3]f32 = .{ b[0][0] + (@as(f32, @floatFromInt(c)) + 0.5) * res, y, b[0][2] + (@as(f32, @floatFromInt(r)) + 0.5) * res };
        const set = [_]struct { Kind, u2 }{ .{ .attack_base, 1 }, .{ .attack, 1 }, .{ .defend, 2 }, .{ .explore, 3 }, .{ .resource, 2 } };
        for (set) |k| try s.goals.append(s.gpa, .{ .kind = k[0], .class = k[1], .pos = pos });
    };
    s.grid_done = true;
}

/// Process_Squad_Changes and Add_Agent: new ships join, dead ones leave.
fn updateAgents(s: *Scheduler, w: *const World, team: i32) !void {
    // Dead agents leave their squads.
    var i: usize = 0;
    while (i < s.agents.items.len) {
        const a = s.agents.items[i];
        const e = w.getConst(a.id);
        if (e == null or !e.?.alive or e.?.team != team) {
            const q = &s.squads.items[a.squad];
            if (std.mem.indexOfScalar(u32, q.items, a.id)) |k| _ = q.orderedRemove(k);
            _ = s.agents.swapRemove(i);
            continue;
        }
        i += 1;
    }
    // Escorted crafts that are gone end their escort goals.
    var g: usize = 0;
    while (g < s.goals.items.len) {
        const goal = &s.goals.items[g];
        if (goal.kind == .escort) {
            const e = w.getConst(goal.target);
            if (e == null or !e.?.alive or e.?.team != team) {
                goal.agents.deinit(s.gpa);
                _ = s.goals.swapRemove(g);
                continue;
            }
        }
        g += 1;
    }
    for (w.entities.items) |*e| {
        if (e.team != team) continue;
        switch (role(e)) {
            .none => {},
            .agent => if (s.agentIndex(e.id) == null and e.complete()) {
                const q = try s.newSquad();
                try s.squads.items[q].append(s.gpa, e.id);
                try s.agents.append(s.gpa, .{ .id = e.id, .squad = q });
            },
            .escorted => {
                for (s.goals.items) |x| {
                    if (x.kind == .escort and x.target == e.id) break;
                } else if (e.complete()) try s.goals.append(s.gpa, .{ .kind = .escort, .class = 2, .pos = e.position, .target = e.id });
            },
        }
    }
}

/// The parts of the raw priorities every goal shares.
fn common(m: *const strategic.Map, p: *const Params, pos: [3]f32) f64 {
    const i = m.cellClamped(pos);
    return @as(f64, @floatFromInt(m.to_enemy[i] * p.distance_from_enemy_priority_modifier + m.to_empire[i] * p.distance_from_home_priority_modifier));
}

fn perimeter(m: *const strategic.Map, p: *const Params, pos: [3]f32, v: f64) i32 {
    const i = m.cellClamped(pos);
    const total = if (m.to_empire[i] == 1) v + @as(f64, @floatFromInt(p.perimeter_priority)) else v;
    return @intFromFloat(std.math.clamp(@trunc(total), -2147483647, 2147483647));
}

/// Get_Totally_Complete for each goal type.
fn totallyComplete(w: *const World, m: *const strategic.Map, g: *Goal) bool {
    if (g.complete) return true;
    const i = m.cellClamped(g.pos);
    g.complete = switch (g.kind) {
        .attack_base => m.enemy_empire[i] == 0,
        .attack => m.enemy_craft[i] <= 0,
        .defend => m.empire[i] == 0,
        .explore => m.to_explored[i] != 1,
        .resource => m.resources[i] <= 0,
        .escort => blk: {
            const e = w.getConst(g.target) orelse break :blk true;
            break :blk !e.alive;
        },
        .scripted => false,
    };
    return g.complete;
}

/// Compute_Raw_Priority for each goal type (AttackBaseGoal 0x412700,
/// AttackGoal 0x412d80, DefendGoal 0x413110, EscortGoal 0x4134c0,
/// ExploreGoal 0x413930, ResourceGoal 0x4148e0).
fn rawPriority(w: *const World, m: *const strategic.Map, p: *const Params, g: *Goal) i32 {
    if (totallyComplete(w, m, g)) return bad_utility;
    var pos = g.pos;
    if (g.kind == .escort) if (w.getConst(g.target)) |e| {
        pos = e.position;
    };
    const i = m.cellClamped(pos);
    const f = struct {
        fn i2f(x: i32) f64 {
            return @floatFromInt(x);
        }
    }.i2f;
    const base = common(m, p, pos);
    const death = m.death[i] * f(p.avoid_danger_priority_modifier);
    switch (g.kind) {
        .attack_base => {
            if (m.explored[i] == 0) return bad_utility;
            var v = base + death;
            v += f(m.enemy_empire[i] * p.attack_enemy_base_priority);
            v += m.resources[i] * f(p.resource_priority);
            v += m.enemy_craft[i] * f(p.attack_troops_priority) * -1;
            v += m.intrinsic[i] * f(p.intrinsic_value_bonus);
            return perimeter(m, p, pos, v);
        },
        .attack => {
            if (m.explored[i] == 0 or m.enemy_empire[i] > 0) return bad_utility;
            var v = base + death;
            v += m.resources[i] * f(p.resource_priority);
            v += m.enemy_craft[i] * f(p.attack_troops_priority);
            v += m.threat[i] * p.threatModifier;
            v += m.intrinsic[i] * f(p.intrinsic_value_bonus);
            return perimeter(m, p, pos, v);
        },
        .defend => {
            var v = base - death;
            v += f(m.empire[i] * p.defend_priority);
            v += m.resources[i] * f(p.resource_priority);
            v += m.enemy_craft[i] * f(p.attack_troops_priority);
            v += m.threat[i] * p.threatModifier;
            return perimeter(m, p, pos, v);
        },
        .escort => return perimeter(m, p, pos, base + f(p.escort_priority)),
        .explore => {
            if (m.to_explored[i] != 1) return bad_utility;
            var v = base + f(p.exploration_priority);
            v -= f(m.explore_failures[i] * p.explorationFailurePenalty);
            return perimeter(m, p, pos, v);
        },
        .resource => {
            if (m.explored[i] == 0) return bad_utility;
            var v = base + death;
            v += m.resources[i] * f(p.resource_priority);
            v += m.enemy_craft[i] * f(p.attack_troops_priority);
            return perimeter(m, p, pos, v);
        },
        .scripted => return bad_utility,
    }
}

/// Compute_Needed_Troop_Flow: the agents (min force) and the defense
/// (threat × max_matching_force_ratio) a goal needs.
fn neededForce(m: *const strategic.Map, p: *const Params, g: *const Goal) Strength {
    const threat: f32 = @floatCast(m.threatAt(g.pos) * p.max_matching_force_ratio);
    return switch (g.kind) {
        .attack_base, .attack => .{ .count = p.min_attack_force, .defense = threat },
        .defend => .{ .count = p.min_defense_force, .defense = threat },
        .resource => .{ .count = p.min_resource_force, .defense = threat },
        .explore => .{ .count = p.min_exploration_force },
        .escort => .{ .count = p.min_escort_force },
        .scripted => .{},
    };
}

fn satisfied(g: *const Goal) bool {
    return !g.need.greater(g.committed);
}

/// STGoal::Compute_Matching_Value (0x414cf0) for one agent.
fn agentValue(w: *const World, g: *const Goal, p: *const Params, id: u32) i32 {
    if (g.priority == bad_utility) return bad_utility;
    const e = w.getConst(id) orelse return bad_utility;
    if (!canBid(e)) return bad_utility;
    // Our departure from the original: stations cannot join goals that
    // move (attack, explore, escort). The original lets turrets and yards
    // bid, and an attack fleet holding one never finishes moving in.
    if (!e.movement.canMove() and movingGoal(g.kind)) return bad_utility;
    // OpenSA2 computer players only: a scout does not go exploring while
    // its team has no finished shipyard. The build lists want one scout
    // early and cannot replace it without a yard, so a scout lost that
    // early stops the original computer player's building for good.
    if (g.kind == .explore and opensa2(w, e.team)) if (e.object_type) |t| if (t.scout and !hasShipyard(w, e.team)) return bad_utility;
    const d = @abs(e.position[0] - g.pos[0]) + @abs(e.position[1] - g.pos[1]) + @abs(e.position[2] - g.pos[2]);
    const m: i64 = @intFromFloat(@trunc(d * p.distance_from_goal_match_modifier));
    return @intCast(std.math.clamp(@as(i64, g.priority) + m + 1, std.math.minInt(i32) + 1, std.math.maxInt(i32)));
}

fn release(s: *Scheduler, w: *const World, g: *Goal) void {
    for (g.agents.items) |id| if (s.agentIndex(id)) |k| {
        s.agents.items[k].used = false;
    };
    g.agents.clearRetainingCapacity();
    g.committed = .{};
    _ = w;
}

/// Form_Squad_From_Goal: a goal's agents become one squad.
fn formSquad(s: *Scheduler, g: *Goal) !void {
    if (g.agents.items.len == 0) return;
    const q = try s.newSquad();
    for (g.agents.items) |id| if (s.agentIndex(id)) |k| {
        const a = &s.agents.items[k];
        if (a.squad == q) continue;
        const old = &s.squads.items[a.squad];
        if (std.mem.indexOfScalar(u32, old.items, id)) |x| _ = old.orderedRemove(x);
        a.squad = q;
        a.used = false;
        try s.squads.items[q].append(s.gpa, id);
    };
    g.agents.clearRetainingCapacity();
    g.committed = .{};
}

/// One strategy period of the scheduler. `orders` receives the goals
/// executed this period with their ships.
pub fn update(s: *Scheduler, w: *const World, m: *const strategic.Map, team: i32, p: Params, orders: *std.ArrayList(Order), arena: std.mem.Allocator) !void {
    if (!s.grid_done) try insertGrid(s, w);
    try updateAgents(s, w, team);

    // Prioritize_Goals.
    for (s.goals.items) |*g| {
        g.complete = false;
        g.priority = rawPriority(w, m, &p, g);
        if (g.complete and g.agents.items.len > 0) try formSquad(s, g);
        g.need = neededForce(m, &p, g);
    }
    // Prune_Goals: per class by priority, the first MAX_EVAL of each type.
    const order = try arena.alloc(u32, s.goals.items.len);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    const Ctx = struct {
        goals: []const Goal,
        fn less(c: @This(), a: u32, b: u32) bool {
            const ga = c.goals[a];
            const gb = c.goals[b];
            if (ga.class != gb.class) return ga.class < gb.class;
            return ga.priority > gb.priority;
        }
    };
    std.mem.sort(u32, order, Ctx{ .goals = s.goals.items }, Ctx.less);
    var evals: [7]i32 = @splat(0);
    for (order) |gi| {
        const g = &s.goals.items[gi];
        const k = @backingInt(g.kind);
        g.executing = false;
        g.rejected = false;
        g.evaluated = (evals[k] < p.max_eval[k] or p.max_eval[k] == -99999) and g.priority != bad_utility and !g.complete;
        if (g.evaluated) evals[k] += 1;
    }

    // Sort_Matches: every agent is free again; the pairings are scored.
    for (s.goals.items) |*g| {
        g.agents.clearRetainingCapacity();
        g.committed = .{};
    }
    for (s.agents.items) |*a| a.used = false;
    s.plans.clearRetainingCapacity();
    for (s.goals.items, 0..) |*g, gi| {
        if (!g.evaluated) continue;
        for (s.squads.items, 0..) |q, qi| {
            if (q.items.len == 0) continue;
            var sum: i64 = 0;
            var n: i64 = 0;
            for (q.items) |id| {
                const v = agentValue(w, g, &p, id);
                if (v > bad_utility) {
                    sum += v;
                    n += 1;
                }
            }
            if (n == 0) continue;
            try s.plans.append(s.gpa, .{ .goal = @intCast(gi), .squad = @intCast(qi), .value = @intCast(@divTrunc(sum, n)) });
        }
    }
    std.mem.sort(Plan, s.plans.items, {}, struct {
        fn f(_: void, a: Plan, b: Plan) bool {
            return a.value > b.value;
        }
    }.f);

    // Match_Resources runs on five AI rounds of the period
    // ((round % period) / 5 == team), each pass ending with
    // Free_Undercommitted_Goal. A goal executed again sends its ships
    // anew; the last order of each goal is kept.
    var execs: [7]i32 = @splat(0);
    var committed: usize = 0;
    const last = try arena.alloc(?usize, s.goals.items.len);
    @memset(last, null);
    for (0..5) |_| try matchResources(s, w, &p, &execs, &committed, orders, last, arena);
}

fn matchResources(s: *Scheduler, w: *const World, p: *const Params, execs: *[7]i32, committed: *usize, orders: *std.ArrayList(Order), last: []?usize, arena: std.mem.Allocator) !void {
    const total = s.agents.items.len;
    for (s.plans.items) |plan| {
        if (committed.* >= total) break;
        const g = &s.goals.items[plan.goal];
        const k = @backingInt(g.kind);
        if (!g.executing and execs[k] >= p.max_exec[k]) {
            if (!g.rejected) {
                committed.* -|= g.agents.items.len;
                release(s, w, g);
                g.rejected = true;
            }
            continue;
        }
        // Plan::Commit_Agents: every free agent of the squad, unless the
        // goal is met or done.
        if (satisfied(g) or g.complete) continue;
        var n: usize = 0;
        for (s.squads.items[plan.squad].items) |id| {
            const ai = s.agentIndex(id) orelse continue;
            const a = &s.agents.items[ai];
            if (a.used or agentValue(w, g, p, id) == bad_utility) continue;
            a.used = true;
            try g.agents.append(s.gpa, id);
            const e = w.getConst(id).?;
            const st = strengthOf(e);
            g.committed.count += st.count;
            g.committed.defense += st.defense;
            g.committed.value += st.value;
            n += 1;
        }
        committed.* += n;
        if (n == 0) continue;
        // STGoal::Execute_Task.
        const was = g.executing;
        if (satisfied(g)) {
            g.executing = true;
            const o: Order = .{ .kind = g.kind, .pos = g.pos, .target = g.target, .ships = try arena.dupe(u32, g.agents.items) };
            if (last[plan.goal]) |li| orders.items[li] = o else {
                last[plan.goal] = orders.items.len;
                try orders.append(arena, o);
            }
        }
        if (!was and g.executing) execs[k] += 1;
    }

    // Free_Undercommitted_Goal: the lowest priority goal that has agents
    // but not enough lets them go.
    var worst: ?*Goal = null;
    for (s.goals.items) |*g| {
        if (!g.evaluated or satisfied(g) or g.agents.items.len == 0) continue;
        if (worst == null or g.priority < worst.?.priority) worst = g;
    }
    if (worst) |g| {
        committed.* -|= g.agents.items.len;
        release(s, w, g);
    }
}

const testing = std.testing;

test "goals: priorities, pruning and matching" {
    var m = try strategic.Map.init(testing.allocator, .{ .{ 0, 0, 0 }, .{ 1600, 0, 1600 } });
    defer m.deinit();
    var s: Scheduler = .{ .gpa = testing.allocator };
    defer s.deinit();
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    var p: Params = .{};
    // An unexplored attack goal is worthless; explored with an enemy
    // starbase it is worth attack_enemy_base_priority.
    var g: Goal = .{ .kind = .attack_base, .class = 1, .pos = .{ 400, 0, 1200 } };
    try testing.expectEqual(bad_utility, rawPriority(&w, &m, &p, &g));
    const i = m.cellClamped(g.pos);
    m.explored[i] = 1;
    m.enemy_empire[i] = 1;
    g.complete = false;
    try testing.expectEqual(@as(i32, 1500), rawPriority(&w, &m, &p, &g));
    // An explore goal only on the frontier.
    var x: Goal = .{ .kind = .explore, .class = 3, .pos = .{ 1200, 0, 400 } };
    m.to_explored[m.cellClamped(x.pos)] = 1;
    try testing.expectEqual(@as(i32, 1000), rawPriority(&w, &m, &p, &x));
    // The force a goal needs; satisfied once every part is met.
    m.threat[i] = 100;
    g.need = neededForce(&m, &p, &g);
    try testing.expectEqual(@as(f32, 150), g.need.defense);
    g.committed = .{ .count = 1, .defense = 149 };
    try testing.expect(!satisfied(&g));
    g.committed.defense = 150;
    try testing.expect(satisfied(&g));
    _ = &s;
}

test "goals: stations stay out of goals that move" {
    var w = World.init(testing.allocator, 2);
    defer w.deinit();
    const ship: types.ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const turret: types.ObjectType = .{ .odf = "turret", .kind = .station, .max_health = 100 };
    const a = try w.spawn(world_mod.makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "s"));
    const b = try w.spawn(world_mod.makeEntity(&turret, 1, .{ 0, 0, 0 }, 0, "t"));
    const p: Params = .{};
    const attack: Goal = .{ .kind = .attack, .class = 1, .pos = .{ 100, 0, 0 }, .priority = 500 };
    const defend: Goal = .{ .kind = .defend, .class = 1, .pos = .{ 100, 0, 0 }, .priority = 500 };
    try testing.expect(agentValue(&w, &attack, &p, a) != bad_utility);
    try testing.expectEqual(bad_utility, agentValue(&w, &attack, &p, b));
    try testing.expect(agentValue(&w, &defend, &p, b) != bad_utility);
}

test "goals: ships built as starbases or mining stations, and colony ships, never bid" {
    var w = World.init(testing.allocator, 2);
    defer w.deinit();
    const mv: types.Movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 };
    // `ship = 1` with classLabel "starbase" / "mining": the 8472
    // mothership and transmuter.
    const mothership: types.ObjectType = .{ .odf = "8472_mothership", .kind = .ship, .class_kind = .starbase, .max_health = 100, .movement = mv };
    const transmuter: types.ObjectType = .{ .odf = "8472_transmuter", .kind = .ship, .class_kind = .mining, .max_health = 100, .movement = mv };
    const colony: types.ObjectType = .{ .odf = "fcolony", .kind = .ship, .colony_ship = true, .max_health = 100, .movement = mv };
    const c = try w.spawn(world_mod.makeEntity(&colony, 1, .{ 0, 0, 0 }, 0, "c"));
    const a = try w.spawn(world_mod.makeEntity(&mothership, 1, .{ 0, 0, 0 }, 0, "m"));
    const b = try w.spawn(world_mod.makeEntity(&transmuter, 1, .{ 0, 0, 0 }, 0, "t"));
    const p: Params = .{};
    for ([_]Kind{ .attack, .explore, .defend }) |k| {
        const g: Goal = .{ .kind = k, .class = 1, .pos = .{ 100, 0, 0 }, .priority = 500 };
        try testing.expectEqual(bad_utility, agentValue(&w, &g, &p, a));
        try testing.expectEqual(bad_utility, agentValue(&w, &g, &p, b));
        try testing.expectEqual(bad_utility, agentValue(&w, &g, &p, c));
    }
}
