//! A computer player's fleets, as the original's AIFleet classes
//! (docs/re/ai.md, "Fleets"). An executed goal makes a fleet of its
//! ships; a ship belongs to one fleet at a time (Craft::SetAIFleet). Each
//! fleet type runs its own stages:
//!
//! - AttackFleet (attack goals): rally for 4 s, move in, and once at most a
//!   quarter of the ships are over 700 from the goal and one is within
//!   300, attack (AiCommand 6 without a target) until no ship has been hit
//!   for 20 s and 7 s have passed; then idle.
//! - SiegeFleet (attack base goals): rally 1400 short of the goal, on the
//!   side the fleet comes from, until every ship is within 1000 or 60 s
//!   pass; breach: take out the enemy defenses near the base one by one
//!   with the heavy ships (shipType A, else B/C/D/X); then attack the
//!   base; a siege without ships to breach with rallies again.
//! - DefendFleet (defend and resource goals): rally until every ship is
//!   within 1000 or 15 s pass; defend: attack whoever hits the stations
//!   within 750 or the fleet; every 20 s without a fight, move to a random
//!   point within 750.
//! - ExploreFleet: rally until every ship is within 250 or 60 s pass, wait
//!   4 s, then scout (AiCommand 24): fly to random unexplored cells near
//!   the ship, or with the strategy's scoutRandomlyRatio anywhere.
//! - AIStrikeForceFleet: an AttackFleet of up to 16 ships that stays
//!   together between attacks. New crafts join at random
//!   (fleetAIRatio); each strategy period idle strike forces, or ones on
//!   a goal of a fifth less priority, take the top attack goals until
//!   their strength covers the goal's need; distress calls send the idle
//!   ones too.

const std = @import("std");
const world_mod = @import("world.zig");
const World = world_mod.World;
const Entity = world_mod.Entity;
const types = @import("types.zig");
const strategic = world_mod.strategic;

// The cfg_ values of the game (all as compiled; RTS_CFG.h sets none of
// these).
const attack_rally_wait = 4.0;
const attack_attack_wait = 7.0;
const attack_max_distance = 700.0;
const attack_close_distance = 300.0;
const attack_failure_rate = 0.25;
const defend_max_rally_time = 15.0;
const defend_wait_time = 20.0;
const defend_under_attack_time = 6.0;
const defend_max_rally_distance = 1000.0;
const defensive_radius = 750.0;
const explore_max_rally_time = 60.0;
const explore_wait_time = 4.0;
const explore_max_rally_distance = 250.0;
const siege_rally_distance = 1400.0;
const siege_max_rally_time = 60.0;
const siege_max_rally_distance = 1000.0;
const siege_turret_buffer = 400.0;
const siege_recompute_defenses_time = 30.0;
/// UnderAttack(20) in the attack stage.
const attack_under_attack_time = 20.0;

pub const Kind = enum(u2) { attack, siege, defend, explore };

pub const Fleet = struct {
    kind: Kind,
    ships: std.ArrayList(u32) = .empty,
    dest: [3]f32,
    rally: [3]f32 = .{ 0, 0, 0 },
    /// The goal's target for sieges (the base).
    target: u32 = 0,
    stage: u8 = 0,
    stage_time: f32 = 0,
    wait_time: f32 = 0,
    /// SiegeFleet: the defenses to take out, recomputed every 30 s.
    breach: std.ArrayList(u32) = .empty,
    breach_time: f32 = -1000,
    /// AIStrikeForceFleet (an attack fleet): +0xcc the strike stage (busy
    /// on a goal) and +0xd0 the goal's raw priority (FLT_MIN when idle).
    strike: bool = false,
    strike_busy: bool = false,
    strike_priority: f32 = std.math.floatMin(f32),

    pub fn deinit(f: *Fleet, gpa: std.mem.Allocator) void {
        f.ships.deinit(gpa);
        f.breach.deinit(gpa);
    }
};

fn now(w: *const World) f32 {
    return @as(f32, @floatFromInt(w.tick)) * world_mod.dt;
}

fn alive(w: *World, id: u32, team: i32) ?*Entity {
    const e = w.get(id) orelse return null;
    if (!e.alive or e.team != team) return null;
    return e;
}

fn underAttack(w: *const World, e: *const Entity, seconds: f32) bool {
    if (e.last_hit_tick == 0) return false;
    return @as(f32, @floatFromInt(w.tick - e.last_hit_tick)) * world_mod.dt <= seconds;
}

/// AIFleet::SendFleet: the ships move to `pos` (Broadcast_Go_Command,
/// AiCommand 4), spread on a small grid so they do not stack.
fn send(w: *World, f: *const Fleet, pos: [3]f32) void {
    for (f.ships.items, 0..) |id, i| {
        const e = w.get(id) orelse continue;
        const k: f32 = @floatFromInt(i);
        const off: [2]f32 = .{ (@mod(k, 3) - 1) * 120, (@floor(k / 3) - 1) * 120 };
        w.order(id, .{ pos[0] + off[0], e.position[1], pos[2] + off[1] });
    }
}

/// The original measures fleet distances in 3D, but its ships fly to the
/// goal's height; ours move flat, so a goal at the map's mid height (the
/// goal grid's) would stay hundreds of units away and an attack fleet
/// would never finish moving in. Distances here are in the plane.
fn distXZ(a: [3]f32, b: [3]f32) f32 {
    const dx = a[0] - b[0];
    const dz = a[2] - b[2];
    return @sqrt(dx * dx + dz * dz);
}

/// Every ship within `d` of `p`.
fn allWithin(w: *World, f: *const Fleet, team: i32, p: [3]f32, d: f32) bool {
    for (f.ships.items) |id| {
        const e = alive(w, id, team) orelse continue;
        if (distXZ(e.position, p) > d) return false;
    }
    return true;
}

/// AiCommand 6 without a target: the nearest enemy in sight.
fn attackNearest(w: *World, e: *Entity) void {
    if (e.object_type == null) return;
    const scan = w.scanRange(e);
    const range = if (scan > 0) scan else 1000;
    var best: ?u32 = null;
    var best_d: f32 = std.math.inf(f32);
    for (w.entities.items) |*o| {
        if (!o.alive or !w.hostile(e, o)) continue;
        if (o.seen & (@as(u16, 1) << @intCast(e.team)) == 0) continue;
        const d = distXZ(o.position, e.position);
        if (d < range and d < best_d) {
            best_d = d;
            best = o.id;
        }
    }
    if (best) |b| w.orderAttack(e.id, b);
}

/// AIFleet::DefendTheseShips: a defended craft hit within `seconds` by
/// a craft that is still there draws the fleet's free ships onto it.
fn defendThese(w: *World, f: *const Fleet, team: i32, ids: []const u32, seconds: f32) bool {
    for (ids) |id| {
        const e = w.getConst(id) orelse continue;
        if (!e.alive or !underAttack(w, e, seconds)) continue;
        const by = e.last_attacker;
        const a = w.getConst(by) orelse continue;
        if (!a.alive or a.team == team or a.crewless()) continue;
        for (f.ships.items) |sid| {
            const s = alive(w, sid, team) orelse continue;
            if (s.attack == null) w.orderAttack(sid, by);
        }
        return true;
    }
    return false;
}

/// AIFleet::ProcessFleetAI: ships that died or changed sides leave;
/// stations leave every fleet but a defending one.
fn weed(w: *World, f: *Fleet, team: i32) void {
    var i: usize = 0;
    while (i < f.ships.items.len) {
        const e = alive(w, f.ships.items[i], team);
        // Immobile members (stations, from fleets made before goals
        // refused them) would hold a moving fleet forever.
        if (e == null or (f.kind != .defend and !e.?.movement.canMove())) {
            _ = f.ships.orderedRemove(i);
        } else i += 1;
    }
}

pub fn process(w: *World, m: *strategic.Map, f: *Fleet, team: i32, scout_random: f64) void {
    weed(w, f, team);
    if (f.ships.items.len == 0) return;
    // AIStrikeForceFleet::ProcessFleetAI: a strike force whose attack is
    // over is free again.
    if (f.strike and f.stage == 0) {
        f.strike_busy = false;
        f.strike_priority = std.math.floatMin(f32);
    }
    switch (f.kind) {
        .attack => attackFleet(w, f, team),
        .siege => siegeFleet(w, f, team),
        .defend => defendFleet(w, f, team),
        .explore => exploreFleet(w, m, f, team, scout_random),
    }
}

/// Terrain::Keep_Point_On_Map (0x49bad0) with the edge buffer, as
/// STGoal::Execute_Task does to a goal's position: a goal cell's centre
/// can lie past the map's edge, where ships never get close enough to
/// finish moving in. (Execute_Task also picks a random height in the
/// middle half of the map's; our moves are flat, so the height stays.)
pub fn onMap(w: *const World, pos: [3]f32) [3]f32 {
    const b = w.bounds orelse return pos;
    const buffer = 100; // MAP_EDGE_BUFFER
    const epsilon = 0.1; // MAP_EDGE_EPSILON
    var p = pos;
    inline for (.{ 0, 2 }) |k| {
        if (p[k] > b[1][k] - buffer) p[k] = b[1][k] - buffer - epsilon;
        if (p[k] < b[0][k] + buffer) p[k] = b[0][k] + buffer;
    }
    return p;
}

/// A strike force on its way to `pos` (SetAttackStage(0), then the
/// attack fleet's go: rally and move in).
pub fn strikeAt(w: *World, f: *Fleet, pos: [3]f32, priority: f32) void {
    f.dest = onMap(w, pos);
    f.stage = 1;
    f.stage_time = now(w);
    f.strike_busy = true;
    f.strike_priority = priority;
}

/// The fleet's strength for strike force matching (AIFleet +0x10): the
/// ships' defense, attackPower × maxHealth as for the goals.
pub fn strength(w: *World, f: *const Fleet, team: i32) f32 {
    var sum: f32 = 0;
    for (f.ships.items) |id| if (alive(w, id, team)) |e| {
        const t = e.object_type orelse continue;
        sum += t.attack_power * t.max_health;
    };
    return sum;
}

/// Starts a fleet on its goal (the stage after idle: the destination is
/// set).
pub fn start(w: *World, f: *Fleet, team: i32) void {
    f.stage_time = now(w);
    switch (f.kind) {
        .attack => f.stage = 1,
        .siege => startSiegeRally(w, f, team),
        .defend, .explore => {
            f.stage = 1;
            f.rally = f.dest;
            send(w, f, f.rally);
        },
    }
}

fn attackFleet(w: *World, f: *Fleet, team: i32) void {
    switch (f.stage) {
        1 => if (now(w) - f.stage_time >= attack_rally_wait) {
            f.stage = 2;
            send(w, f, f.dest);
        },
        2 => {
            // MoveInIsSuccessful.
            var failed: usize = 0;
            var close = false;
            const n = f.ships.items.len;
            for (f.ships.items) |id| {
                const e = alive(w, id, team) orelse continue;
                const d = distXZ(e.position, f.dest);
                if (d > attack_max_distance) {
                    failed += 1;
                    if (@as(f32, @floatFromInt(failed)) / @as(f32, @floatFromInt(n)) >= attack_failure_rate) return;
                } else if (d < attack_close_distance) close = true;
            }
            if (!close) return;
            f.stage = 3;
            f.wait_time = now(w);
            for (f.ships.items) |id| if (alive(w, id, team)) |e| attackNearest(w, e);
        },
        3 => {
            for (f.ships.items) |id| {
                const e = alive(w, id, team) orelse continue;
                if (underAttack(w, e, attack_under_attack_time)) return;
            }
            if (now(w) - f.wait_time > attack_attack_wait) f.stage = 0;
        },
        else => {},
    }
}

/// SiegeFleet::ChooseRallyLocation: 1400 short of the goal, on the side
/// of the first ship.
fn startSiegeRally(w: *World, f: *Fleet, team: i32) void {
    f.stage = 1;
    f.stage_time = now(w);
    var dir: [3]f32 = .{ 1, 0, 0 };
    for (f.ships.items) |id| if (alive(w, id, team)) |e| {
        const d = [3]f32{ e.position[0] - f.dest[0], e.position[1] - f.dest[1], e.position[2] - f.dest[2] };
        const l = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
        if (l > 0) dir = .{ d[0] / l, d[1] / l, d[2] / l };
        break;
    };
    f.rally = .{ f.dest[0] + dir[0] * siege_rally_distance, f.dest[1] + dir[1] * siege_rally_distance, f.dest[2] + dir[2] * siege_rally_distance };
    send(w, f, f.rally);
}

/// shipType: A → the breaching group; B, C, D, X → the second group
/// (AIFleet::AddShip's split).
fn breachGroup(e: *const Entity) u2 {
    const t = e.object_type orelse return 0;
    return switch (t.ship_type) {
        'A' => 1,
        'B', 'C', 'D', 'X' => 2,
        else => 0,
    };
}

/// SiegeFleet::AddDefensesToBreachList: enemy stations with weapons that
/// cover the base (their range + 400).
fn addDefenses(w: *World, f: *Fleet, team: i32, force: bool) !void {
    if (!force and now(w) - f.breach_time < siege_recompute_defenses_time) {
        var i: usize = 0;
        while (i < f.breach.items.len) {
            const e = w.getConst(f.breach.items[i]);
            if (e == null or !e.?.alive) _ = f.breach.orderedRemove(i) else i += 1;
        }
        return;
    }
    f.breach_time = now(w);
    f.breach.clearRetainingCapacity();
    for (w.entities.items) |*e| {
        if (!e.alive or e.team == team or e.team <= 0) continue;
        const t = e.object_type orelse continue;
        if (!types.isStation(t.kind) or t.kind == .starbase or e.weapons().len == 0) continue;
        var reach: f32 = 0;
        for (e.weapons()) |wp| reach = @max(reach, wp.range);
        if (distXZ(e.position, f.dest) <= reach + siege_turret_buffer) try f.breach.append(w.gpa, e.id);
    }
}

fn siegeFleet(w: *World, f: *Fleet, team: i32) void {
    switch (f.stage) {
        1 => if (allWithin(w, f, team, f.rally, siege_max_rally_distance) or now(w) - f.stage_time >= siege_max_rally_time) {
            f.stage = 2;
            addDefenses(w, f, team, true) catch {};
        },
        2, 3 => {
            addDefenses(w, f, team, false) catch {};
            if (f.breach.items.len == 0) {
                if (f.stage == 2) {
                    // StartSiegeAttack: on to the base.
                    f.stage = 3;
                    send(w, f, f.dest);
                    if (w.getConst(f.target)) |t| if (t.alive) for (f.ships.items) |id| w.orderAttack(id, f.target);
                }
            } else {
                // TakeOutNextDefense with the heavy ships (shipType A, else
                // B/C/D/X); without any, the siege falls back to defending.
                const def = f.breach.items[0];
                var used = false;
                for ([_]u2{ 1, 2 }) |g| {
                    for (f.ships.items) |id| {
                        const e = alive(w, id, team) orelse continue;
                        if (breachGroup(e) != g) continue;
                        if (e.attack == null or e.attack.? != def) w.orderAttack(id, def);
                        used = true;
                    }
                    if (used) break;
                }
                if (!used and f.stage == 2) f.stage = 4;
            }
            _ = defendThese(w, f, team, f.ships.items, 0.5);
        },
        4 => startSiegeRally(w, f, team),
        else => {},
    }
}

fn defendFleet(w: *World, f: *Fleet, team: i32) void {
    switch (f.stage) {
        1 => if (allWithin(w, f, team, f.rally, defend_max_rally_distance) or now(w) - f.stage_time >= defend_max_rally_time) {
            f.stage = 2;
            f.wait_time = now(w);
            for (f.ships.items) |id| if (alive(w, id, team)) |e| attackNearest(w, e);
        },
        2 => {
            // Every 20 s without a fight: a random point within 750.
            if (now(w) - f.wait_time >= defend_wait_time) {
                var fighting = false;
                for (f.ships.items) |id| if (alive(w, id, team)) |e| {
                    if (underAttack(w, e, defend_under_attack_time)) fighting = true;
                };
                if (!fighting) {
                    var rng = std.Random.DefaultPrng.init(w.tick ^ f.ships.items[0]);
                    const r = rng.random();
                    const a = r.float(f32) * std.math.tau;
                    const d = r.float(f32) * defensive_radius;
                    send(w, f, .{ f.dest[0] + @cos(a) * d, f.dest[1], f.dest[2] + @sin(a) * d });
                    f.wait_time = now(w);
                }
            }
            // DefendAgainstAttacks: the stations near the goal, then the
            // fleet.
            var stations: [32]u32 = undefined;
            var n: usize = 0;
            for (w.entities.items) |*e| {
                if (n == stations.len) break;
                if (!e.alive or e.team != team) continue;
                const t = e.object_type orelse continue;
                if (!types.isStation(t.kind)) continue;
                if (distXZ(e.position, f.dest) > defensive_radius) continue;
                stations[n] = e.id;
                n += 1;
            }
            if (!defendThese(w, f, team, stations[0..n], defend_under_attack_time)) _ = defendThese(w, f, team, f.ships.items, defend_under_attack_time);
        },
        else => {},
    }
}

fn exploreFleet(w: *World, m: *strategic.Map, f: *Fleet, team: i32, scout_random: f64) void {
    switch (f.stage) {
        1 => if (allWithin(w, f, team, f.rally, explore_max_rally_distance) or now(w) - f.stage_time >= explore_max_rally_time) {
            f.stage = 2;
            f.wait_time = now(w);
        },
        2 => if (now(w) - f.wait_time > explore_wait_time) {
            f.stage = 3;
            for (f.ships.items) |id| if (alive(w, id, team)) |e| scout(w, m, e, scout_random);
        },
        // Ships that stopped scout again; one attacked flees first.
        3 => for (f.ships.items) |id| if (alive(w, id, team)) |e| {
            if (scoutFlee(w, e, team)) continue;
            if (e.goal == null and e.attack == null) scout(w, m, e, scout_random);
        },
        else => {},
    }
}

/// CraftProcess::Scout (0x4362a0): a scout hit within the last second
/// (GameObject::UnderAttack(1)) that is not fleeing yet flees to
/// GetFleeLocation (0x434bd0): its team's nearest shipyard (starbases
/// count) out by 1.2 x the yard's radius on the scout's side, at warp
/// when that is over 1000 away. Ours scouts on once it is there and no
/// longer under fire. True while fleeing.
fn scoutFlee(w: *World, e: *Entity, team: i32) bool {
    // UnderAttack(1) is checked every frame in the game; ours runs once
    // a think (ai.think_ticks), so a hit since the last think counts.
    const window: u64 = @max(world_mod.tick_rate, @import("ai.zig").think_ticks);
    const hit_lately = e.last_hit_tick > 0 and w.tick - e.last_hit_tick <= window;
    if (e.scout_fleeing) {
        if (e.goal == null and !hit_lately) {
            e.scout_fleeing = false;
            return false;
        }
        return true;
    }
    if (!hit_lately) return false;
    var best: ?*const Entity = null;
    var best_d: f32 = std.math.inf(f32);
    for (w.entities.items) |*o| {
        if (!o.alive or o.team != team or !o.complete()) continue;
        const t = o.object_type orelse continue;
        if (t.kind != .shipyard and t.kind != .starbase) continue;
        const d = distXZ(o.position, e.position);
        if (d < best_d) {
            best_d = d;
            best = o;
        }
    }
    const yard = best orelse return false;
    const dx = e.position[0] - yard.position[0];
    const dz = e.position[2] - yard.position[2];
    const l = @max(@sqrt(dx * dx + dz * dz), 1e-3);
    const r = 1.2 * World.radiusOf(yard);
    const to: [3]f32 = .{ yard.position[0] + dx / l * r, yard.position[1], yard.position[2] + dz / l * r };
    e.attack = null;
    if (distXZ(e.position, to) > 1000) w.orderWarp(e.id, to) else w.order(e.id, to);
    e.scout_fleeing = true;
    return true;
}

/// CraftProcess::Scout for computer players. Handle_New_Command (0x430000)
/// keeps where the scout order found it (+0xd0) and a search radius of
/// 500 (+0xcc). Each time it stops it goes to a random unexplored cell
/// within that radius of that place (Find_Random_Nearby_Unexplored_Tile
/// 0x428460, leaving out cells in dangerous nebulae); when none is left
/// the radius grows by 500, up to the map's
/// diagonal. With the chance `random` (scoutRandomlyRatio), or once the
/// whole map is searched, it picks a random point on the map instead
/// (ChooseRandomLocationOnMap).
fn scout(w: *World, m: *strategic.Map, e: *Entity, random: f64) void {
    var rng = std.Random.DefaultPrng.init(w.tick ^ e.id);
    if (e.scout_centre == null) {
        e.scout_centre = e.position;
        e.scout_radius = 500;
    }
    if (random > 0 and rng.random().float(f64) < random) return scoutAnywhere(w, e, rng.random());
    const centre = e.scout_centre.?;
    const map_w = @as(f32, @floatFromInt(m.cols)) * strategic.resolution;
    const map_d = @as(f32, @floatFromInt(m.rows)) * strategic.resolution;
    const diagonal = @sqrt(map_w * map_w + map_d * map_d);
    while (true) {
        var found: [256]usize = undefined;
        var n: usize = 0;
        const r2 = e.scout_radius * e.scout_radius;
        for (0..m.rows * m.cols) |i| {
            if (m.explored[i] != 0 or n == found.len) continue;
            const c = m.centre(i, e.position[1]);
            const dx = c[0] - centre[0];
            const dz = c[2] - centre[2];
            if (dx * dx + dz * dz > r2) continue;
            if (w.dangerousNebulaAt(c)) continue;
            found[n] = i;
            n += 1;
        }
        if (n > 0) {
            const i = found[rng.random().uintLessThan(usize, n)];
            w.order(e.id, m.centre(i, e.position[1]));
            return;
        }
        if (e.scout_radius >= diagonal) return scoutAnywhere(w, e, rng.random());
        e.scout_radius += 500;
    }
}

fn scoutAnywhere(w: *World, e: *Entity, r: std.Random) void {
    const b = w.bounds orelse return;
    w.order(e.id, .{ b[0][0] + r.float(f32) * (b[1][0] - b[0][0]), e.position[1], b[0][2] + r.float(f32) * (b[1][2] - b[0][2]) });
}
