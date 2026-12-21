//! A computer player's building, as the original's AIP::Update (0x4219c0)
//! and AI_Base_Building (docs/re/ai.md, "Building"):
//!
//! - AIP::Update_Actual_Units (0x421ba0) takes the team's resources, less
//!   what its producers have queued and not yet paid for; counts its units
//!   by type (a busy construction ship counts the station it is building);
//!   and lists the idle producers: shipyards and other facilities with an
//!   empty queue, construction ships with no job.
//! - AIP::m_Update_Desired_Units (0x424950) walks the build list in order.
//!   For each element (m_Ask_For_Some_Of_These_Units 0x424230) the wanted
//!   count adds up over the elements of the same type; what is missing is
//!   ordered from the idle producers, one item each, while the resources
//!   last. The first element that cannot be done (too few resources, no
//!   idle producer, technology not available) stops the walk until the
//!   next update.
//! - Elements reached their m_buildMAX are done; one whose (negative)
//!   tech level is below the team's is skipped; a built element with a
//!   positive tech level raises the team's (m_UpdateTechnologyLevel).
//! - Stations go to bases (AI_Base_Building::Build_Generic_Station
//!   0x41d5f0): base 0 is the starbase; a mining station opens a new base
//!   at the best resource (Compute_Resource_Priority 0x41cd60); the spot
//!   is the first of a square spiral of 65-unit steps around the base
//!   centre where the station may be placed.

const std = @import("std");
const world_mod = @import("world.zig");
const World = world_mod.World;
const Entity = world_mod.Entity;
const types = @import("types.zig");
const economy = @import("economy.zig");
const aip = @import("aip.zig");
const placement = world_mod.placement;
const strategic = world_mod.strategic;

/// What the walk weighs with: the strategy and the strategic maps.
const Ctx = struct {
    plan: ?*const aip.Plan,
    map: ?*const strategic.Map,
    style: Style = .original,
    /// OpenSA2: what is kept back for a mining station (see update).
    reserve: ?economy.Resources = null,
    tactics: Tactics = .{},
};

/// OpenSA2 strategies beyond the build list, for crew: a team's crew comes
/// only from starbases (the race's crewAccumulationRate each) and colonies
/// (up to 4x that at heavy population), so building faster than crew comes
/// in leaves resources unspent.
pub const Tactics = struct {
    /// Keep a colony ship going while free, safe planets remain.
    colonize: bool = false,
    /// Short of crew but rich: another starbase (up to max_starbases).
    crew_base: bool = false,
    /// Waiting on a busy shipyard but rich: another one (up to max_yards).
    extra_yard: bool = false,

    /// What an OpenSA2 computer player uses on top of `extra`: medium and
    /// hard get another shipyard and the crew starbase (in simulations,
    /// 12-game sets against the same AI without them: medium with the
    /// yard won 12 of 12 at 40 minutes and 10 at 60; hard with both 12 and
    /// 12). Colonising more made no difference and stays off; easy stays
    /// as it was.
    pub fn forPlayer(style: Style, difficulty: u8, extra: Tactics) Tactics {
        var t = extra;
        if (style == .opensa2 and difficulty >= 4) {
            t.extra_yard = true;
            t.crew_base = true;
        }
        return t;
    }
};

const max_yards = 3;

const max_starbases = 3;

/// ai.Style (ai.zig imports this file, so it is passed in as a value).
pub const Style = enum(u8) { original, opensa2 };

pub const max_elements = 128;
pub const max_bases = 10;

/// A base (AI_Base_Building::BaseInformation): where its stations go.
pub const Base = struct {
    valid: bool = false,
    x: f32 = 0,
    z: f32 = 0,
    /// The object it was founded at (a starbase, a moon), 0 for none.
    anchor: u32 = 0,
    /// BaseInformation +0x7d8: the strategic map's danger at its centre.
    danger: f32 = 0,
};

/// What the building keeps between updates.
pub const Building = struct {
    /// Which list `built` counts for (a hash of its name).
    list: u64 = 0,
    /// Units ordered from each element (Build_List_Element +0x58).
    built: [max_elements]u16 = @splat(0),
    /// m_techLevel reached.
    tech_level: i32 = 0,
    bases: [max_bases]Base = @splat(.{}),
    /// Why the last walk stopped (AIP +0x84c): 0 it did not, 1..6 short
    /// of crew, officers, dilithium, latinum, metal, biomatter; 7 no idle
    /// producer; 8 technology not available. `stop_at`: the element.
    stop: u8 = 0,
    stop_at: u16 = 0,
};

/// The resources the walk spends from (AIP +0x8..+0x1c).
const Budget = economy.Resources;

fn spend(b: *Budget, c: economy.Resources) void {
    b.crew -= c.crew;
    b.officers -= c.officers;
    b.dilithium -= c.dilithium;
    b.latinum -= c.latinum;
    b.metal -= c.metal;
    b.biomatter -= c.biomatter;
}

/// The last resource the budget is short of, in the game's order (its
/// reason codes 1..6), or null.
fn shortOf(b: Budget, c: economy.Resources) ?u8 {
    var r: ?u8 = null;
    if (b.crew < c.crew) r = 1;
    if (b.officers < c.officers) r = 2;
    if (b.dilithium < c.dilithium) r = 3;
    if (b.latinum < c.latinum) r = 4;
    if (b.metal < c.metal) r = 5;
    if (b.biomatter < c.biomatter) r = 6;
    return r;
}

/// OpenSA2 computer players: when the walk waits on latinum (stop 4), a
/// team with a trading station sells its more plentiful of dilithium and
/// metal there (SELL_RESOURCE: 100 for 70 latinum) until the element can
/// be paid for, keeping `latinum_sale_reserve` of each. The original's
/// computer players never sell, and wait on Ferengi visits and cargo ships.
fn sellForLatinum(w: *World, table: *types.Table, b: *const Building, team: i32, list: []const aip.BuildItem) void {
    if (b.stop != 4 or b.stop_at >= list.len) return;
    const t = table.get(stem(list[b.stop_at].odf)) catch return;
    const want = w.teamCost(team, t).latinum;
    const station = for (w.entities.items) |*e| {
        if (e.team == team and World.isTradingStation(e)) break e.id;
    } else return;
    const r = &w.teams[@intCast(team)];
    while (r.latinum < want) {
        const what: World.Exchange = if (r.dilithium >= r.metal) .dilithium else .metal;
        const have = if (what == .dilithium) r.dilithium else r.metal;
        if (have < latinum_sale_reserve + World.exchange_amount) return;
        if (w.sellResource(station, what) != .done) return;
    }
}

/// What selling for latinum leaves of dilithium or metal.
const latinum_sale_reserve: f32 = 1500;

/// Whether the team has, or has coming, a way to earn latinum: a trading
/// station (Ferengi visits, cargo ships) or a mine with latinum left.
fn earnsLatinum(w: *const World, team: i32) bool {
    if (minedResources(w, team)[@backingInt(types.Cargo.latinum)]) return true;
    for (w.entities.items) |*e| {
        if (!e.alive or e.team != team) continue;
        if (e.object_type) |t| if (t.kind == .trading_station) return true;
        if (e.job) |j| if (j.object_type.kind == .trading_station) return true;
    }
    return false;
}

const max_types = 96;
const metal = @backingInt(types.Cargo.metal);
const dilithium = @backingInt(types.Cargo.dilithium);

/// Counts by ODF name (AIP +0x86c actual, +0x868 desired).
const Counts = struct {
    names: [max_types][]const u8 = undefined,
    actual: [max_types]i32 = @splat(0),
    desired: [max_types]i32 = @splat(0),
    n: usize = 0,

    fn slot(self: *Counts, name: []const u8) ?usize {
        for (self.names[0..self.n], 0..) |x, i| if (std.ascii.eqlIgnoreCase(x, name)) return i;
        if (self.n == max_types) return null;
        self.names[self.n] = name;
        self.n += 1;
        return self.n - 1;
    }
};

fn stem(name: []const u8) []const u8 {
    return if (std.ascii.endsWithIgnoreCase(name, ".odf")) name[0 .. name.len - 4] else name;
}

fn canBuild(t: *const types.ObjectType, odf_name: []const u8) bool {
    for (t.build_items) |item| if (std.ascii.eqlIgnoreCase(stem(item), odf_name)) return true;
    return false;
}

/// Whether the team has a mining station anywhere (finished or going up).
fn anyMiningStation(w: *const World, team: i32) bool {
    for (w.entities.items) |*e| {
        if (!e.alive or e.team != team) continue;
        const t = e.object_type orelse continue;
        if (t.kind == .mining and !t.movement.canMove()) return true;
    }
    return false;
}

/// Built by a construction ship (and placed at a base).
fn needsConstructor(t: *const types.ObjectType) bool {
    return !t.movement.canMove() and t.kind != .ship;
}

/// One AIP::Update for `team` with `list` (its build list) and `plan`
/// (the strategy: checkTechnologyAvailable, the resource tendencies).
pub fn update(w: *World, table: *types.Table, b: *Building, team: i32, list: []const aip.BuildItem, list_name: []const u8, plan: ?*const aip.Plan, map: ?*const strategic.Map, style: Style, tactics: Tactics) void {
    var ctx: Ctx = .{ .plan = plan, .map = map, .style = style, .tactics = tactics };
    // OpenSA2 computer players with no mining station left keep back the
    // price of the list's first one from everything else, so they can
    // always build it again (the original can spend the last of it and
    // stall for good). Not while one stands: holding it back from the
    // start delayed every early build (the research station waited on
    // 1400 metal instead of 1000) and left hard players behind.
    if (style == .opensa2 and !anyMiningStation(w, team)) for (list) |item| {
        const mt = table.get(stem(item.odf)) catch continue;
        if (mt.missing or mt.kind != .mining) continue;
        ctx.reserve = w.teamCost(team, mt);
        break;
    };
    const ti: usize = @intCast(team);
    const h = std.hash.Wyhash.hash(0, list_name);
    if (h != b.list) {
        b.list = h;
        b.built = @splat(0);
    }
    var counts: Counts = .{};
    // Update_Actual_Units: the budget, the counts, the idle producers.
    const res = w.teams[ti];
    var budget: Budget = res;
    var idle: [64]u32 = undefined;
    var n_idle: usize = 0;
    for (w.entities.items) |*e| {
        if (!e.alive or e.team != team or e.special_forces) continue;
        const t = e.object_type orelse continue;
        if (counts.slot(stem(e.odf))) |s| counts.actual[s] += 1;
        // Queued and not yet paid (Producer::GetTotalQueue*Cost).
        for (e.queue, 0..) |q, k| if (q) |qt| {
            if (k == 0 and e.build_paid) continue;
            spend(&budget, w.teamCost(team, qt));
            if (counts.slot(stem(qt.odf))) |s| counts.actual[s] += 1;
        };
        if (!e.complete() or t.build_items.len == 0) continue;
        const mobile = t.movement.canMove() and !World.buildsInPlace(t);
        if (mobile) {
            // A construction ship: idle, or counting what it builds.
            if (e.job) |j| {
                if (j.station == null) if (counts.slot(stem(j.object_type.odf))) |s| {
                    counts.actual[s] += 1;
                };
                if (!j.paid) spend(&budget, w.teamCost(team, j.object_type));
            } else if (n_idle < idle.len) {
                idle[n_idle] = e.id;
                n_idle += 1;
            }
        } else if (e.queueLen() == 0 and n_idle < idle.len and (t.kind != .planet or e.colonized_by == team)) {
            idle[n_idle] = e.id;
            n_idle += 1;
        }
    }

    // m_UpdateTechnologyLevel. With Free Tech (tech level option 4)
    // every level counts as reached.
    const free_tech = w.tech_level == 4;
    for (list) |item| if (item.tech_level > 0) {
        const have = if (counts.slot(stem(item.odf))) |s| counts.actual[s] > 0 else false;
        if (have or free_tech) b.tech_level = @max(b.tech_level, item.tech_level);
    };

    if (style == .opensa2) {
        countLosses(b, list, &counts);
        // A team with no way to mine metal (the Borg have no planet
        // mining station) trades dilithium for it at a recycling station
        // (World.aiRecycleResources): once it has a shipyard it works
        // towards one whenever it can pay for the whole way there. The
        // build list may have one further down, past elements a team
        // short of metal never gets beyond.
        var chain: economy.Resources = .{};
        if (!minedResources(w, team)[metal] and !canMinePlanets(w, table, team) and hasShipyard(w, team)) if (recyclerStep(w, table, team, &chain)) |rt| {
            // Only once the whole way there can be paid for: a first step
            // that leaves too little for the recycler helps nobody.
            if (shortOf(w.teams[ti], chain) == null) {
                for (idle[0..n_idle], 0..) |id, k| {
                    const e = w.get(id) orelse continue;
                    const bt = e.object_type orelse continue;
                    if (!canBuild(bt, rt.odf) or !bt.movement.canMove() or World.buildsInPlace(bt)) continue;
                    if (buildStation(w, table, b, team, e, rt, stem(rt.odf), 0, ctx)) {
                        spend(&budget, w.teamCost(team, rt));
                        std.mem.copyForwards(u32, idle[k .. n_idle - 1], idle[k + 1 .. n_idle]);
                        n_idle -= 1;
                    }
                    break;
                }
            }
        };
    }
    const check_tech = if (plan) |p| p.int("checkTechnologyAvailable", 1) != 0 else true;
    b.stop = 0;
    for (list, 0..) |item, i| {
        if (i >= max_elements) break;
        if (!ask(w, table, b, team, item, i, &counts, &budget, idle[0..], &n_idle, check_tech, ctx)) break;
    }
    if (style == .opensa2) {
        planetCollector(w, b, team);
        sellForLatinum(w, table, b, team, list);
        mineWhatIsShort(w, table, b, team, list, idle[0..n_idle], ctx);
        if (ctx.tactics.colonize) colonizeMore(w, table, team, idle[0..n_idle], ctx);
        if (ctx.tactics.crew_base) crewStarbase(w, table, b, team, list, idle[0..n_idle], ctx);
        if (ctx.tactics.extra_yard) extraYard(w, table, b, team, list, idle[0..n_idle], ctx);
    }
}

/// m_Ask_For_Some_Of_These_Units for element `i`: true when it is
/// satisfied (or skipped), false to stop the walk.
fn ask(w: *World, table: *types.Table, b: *Building, team: i32, item: aip.BuildItem, i: usize, counts: *Counts, budget: *Budget, idle: []u32, n_idle: *usize, check_tech: bool, ctx: Ctx) bool {
    const name = stem(item.odf);
    // BuiltMaxAlready.
    if (item.build_max >= 0 and b.built[i] >= item.build_max) return true;
    if (item.tech_level < 0 and -item.tech_level < b.tech_level) return true;
    const t = table.get(name) catch return true;
    if (t.missing) return true;
    // Free Tech: no research stations or pods are asked for.
    if (w.tech_level == 4 and (t.kind == .research or t.research_pod)) return true;
    // Unlimited resources: no mining, trading or colonising (the game
    // skips mining stations, planet bases, freighters, cargo ships,
    // trading stations and colony ships).
    if (w.unlimited[@intCast(team)] and (t.miner != null or t.dock_rates[0] > 0 or t.planet_base or t.kind == .trading_station or t.colony_ship)) return true;
    const s = counts.slot(name) orelse return true;
    var need = counts.desired[s] - counts.actual[s] + @as(i32, @intFromFloat(@floor(item.count)));
    counts.desired[s] += @intFromFloat(@floor(item.count));
    const cost = w.teamCost(team, t);
    while (need > 0) {
        // The resources are checked once a pass; the pass then orders from
        // every idle producer that can build it while units are wanted,
        // spending into the red if it must.
        b.stop_at = @intCast(i);
        var left = budget.*;
        if (ctx.style == .opensa2) {
            // A mining station is weighed against what the team has: an
            // unpaid order waiting on a resource the team no longer mines
            // must not keep back the station that would mine it.
            if (t.kind == .mining) left = w.teams[@intCast(team)] else if (ctx.reserve) |r| spend(&left, r);
        }
        if (shortOf(left, cost)) |r| {
            b.stop = r;
            // OpenSA2 computer players go on past what needs latinum the
            // team has no way to earn: latinum comes only from a trading
            // station or a latinum mine, and the trading station may be
            // further down the list (cardassian_instant_action_build_list
            // asks for the 450-latinum Drones pod six elements before it).
            if (ctx.style == .opensa2 and left.latinum < cost.latinum and !earnsLatinum(w, team)) return true;
            return false;
        }
        if (check_tech and !w.techAllows(team, name)) {
            b.stop = 8;
            // OpenSA2 computer players go on past what the tech tree does
            // not allow yet: a lost starting scout (fscout needs fyard)
            // must not keep back the shipyard further down the list.
            return ctx.style == .opensa2;
        }
        // The idle producers, from the last (ProducerClass vtable +0x3c:
        // can it build this).
        var built = false;
        var unplaced = false;
        var k = n_idle.*;
        while (k > 0 and need > 0) {
            k -= 1;
            const e = w.get(idle[k]) orelse continue;
            const bt = e.object_type orelse continue;
            if (!canBuild(bt, name) or !w.techPossible(World.builderTeam(e), name)) continue;
            const station = needsConstructor(t) and bt.movement.canMove() and !World.buildsInPlace(bt);
            const ok = if (station)
                buildStation(w, table, b, team, e, t, name, item.base, ctx)
            else if (w.queueBuild(table, e.id, name)) |_| true else |_| false;
            if (!ok) {
                if (station) unplaced = true;
                continue;
            }
            spend(budget, cost);
            b.built[i] +|= 1;
            counts.actual[s] += 1;
            counts.desired[s] += 1;
            std.mem.copyForwards(u32, idle[k .. n_idle.* - 1], idle[k + 1 .. n_idle.*]);
            n_idle.* -= 1;
            need -= 1;
            built = true;
            if (item.build_max >= 0 and b.built[i] >= item.build_max) return true;
        }
        // No producer for it: stop the walk.
        if (!built) {
            b.stop = 7;
            // OpenSA2 computer players go on down the list past a station
            // with nowhere to go, rather than wait on it for good.
            if (unplaced and ctx.style == .opensa2) return true;
            return false;
        }
    }
    return true;
}

/// OpenSA2 computer players: a capped element whose units were lost is
/// opened again, so a destroyed mining station or yard is replaced (the
/// original counts orders and never replaces them). The units still
/// there count for the last elements of their type, so the earliest one
/// is the one reopened and the walk does not wait on a resource that
/// only the lost station gave.
fn countLosses(b: *Building, list: []const aip.BuildItem, counts: *Counts) void {
    var left: [max_types]i32 = counts.actual;
    var i = @min(list.len, max_elements);
    while (i > 0) {
        i -= 1;
        const item = list[i];
        if (item.build_max < 0) continue;
        const s = counts.slot(stem(item.odf)) orelse continue;
        const have: u16 = @intCast(std.math.clamp(left[s], 0, b.built[i]));
        b.built[i] = have;
        left[s] -= have;
    }
}

// ------------------------------------------------------------ bases

fn starbaseNear(w: *const World, team: i32, from: [3]f32) ?*const Entity {
    var best: ?*const Entity = null;
    var best_d: f32 = std.math.inf(f32);
    for (w.entities.items) |*e| {
        if (!e.alive or e.team != team) continue;
        const t = e.object_type orelse continue;
        if (t.kind != .starbase) continue;
        const d = World.distance(from, e.position);
        if (d < best_d) {
            best = e;
            best_d = d;
        }
    }
    return best;
}

fn found(b: *Building, k: usize, at: *const Entity) void {
    b.bases[k] = .{ .valid = true, .x = at.position[0], .z = at.position[2], .anchor = at.id };
}

/// Whether base `k` has a mining station (HasMiningStation 0x41e5e0):
/// one of the team's mining stations within 2000 of its centre.
fn hasMiningStation(w: *const World, b: *const Building, team: i32, k: usize) bool {
    const base = b.bases[k];
    for (w.entities.items) |*e| {
        if (!e.alive or e.team != team) continue;
        const t = e.object_type orelse continue;
        if (t.kind != .mining) continue;
        const dx = e.position[0] - base.x;
        const dz = e.position[2] - base.z;
        if (dx * dx + dz * dz < 2000 * 2000) return true;
    }
    return false;
}

/// Compute_Resource_Priority (0x41cd60): the resource distance
/// multiplier over the distance, plus each resource the station takes
/// times the health multiplier (x 1.25 when infinite), the total then
/// scaled by the tendency for each resource the object holds; the
/// strategic map's danger is added before the resources.
fn resourcePriority(st: *const types.ObjectType, res_e: *const Entity, from: [3]f32, ctx: Ctx, mined: [4]bool) f32 {
    const plan = ctx.plan;
    const get = struct {
        fn f(p: ?*const aip.Plan, k: []const u8, d: f64) f32 {
            return @floatCast(if (p) |x| x.get(k) orelse d else d);
        }
    }.f;
    const dist_mult = get(plan, "resource_distance_multiplier", 10000);
    const health_mult = get(plan, "resource_health_multiplier", 0.0001);
    // By Cargo: dilithium, latinum, metal, biomatter.
    const tendency = [_]f32{ get(plan, "resource_dilithium_tendency", 1), get(plan, "resource_latinum_tendency", 0), get(plan, "resource_metal_tendency", 1), 1 };
    const rt = res_e.object_type.?.resource.?;
    const d = World.distance(from, res_e.position);
    var p: f32 = if (d > 0) dist_mult / d else 0;
    // The danger there: deaths (× 0.0005 when we lost more) and threat.
    if (ctx.map) |m| p += m.danger(res_e.position);
    for (rt.amounts, res_e.left, 0..) |amt, left, k| {
        if (amt <= 0 or st.dock_rates[k] <= 0) continue;
        p += left * health_mult * (if (rt.infinite) @as(f32, 1.25) else 1);
        if (left > 0) p *= tendency[k];
        // OpenSA2 computer players: a resource the team mines nowhere
        // comes first (the original can keep picking dilithium after
        // losing its only metal mine).
        if (ctx.style == .opensa2 and left > 0 and !mined[k]) p *= 10;
    }
    return p;
}

/// OpenSA2 computer players: when the walk waits on a resource (stop 3..6)
/// the team mines nowhere (its only site worked out or lost), an idle
/// construction ship founds a new mining base, the unmined resource
/// first. The original waits for a mining element further down the
/// list, which a team stuck short of the resource never reaches.
fn mineWhatIsShort(w: *World, table: *types.Table, b: *Building, team: i32, list: []const aip.BuildItem, idle: []const u32, ctx: Ctx) void {
    // Stop codes 3..6: dilithium, latinum, metal, biomatter (Cargo order).
    if (b.stop < 3 or b.stop > 6) return;
    const c: usize = b.stop - 3;
    if (minedResources(w, team)[c]) return;
    if (c == metal and planetMetal(w, table, b, team, idle)) return;
    const name, const mt = for (list) |item| {
        const x = table.get(stem(item.odf)) catch continue;
        if (!x.missing and x.kind == .mining and x.dock_rates[c] > 0) break .{ stem(item.odf), x };
    } else return;
    // One at a time: not while one is on its way or going up.
    for (w.entities.items) |*o| {
        if (!o.alive or o.team != team) continue;
        if (o.job) |j| if (j.object_type == mt) return;
        if (o.object_type == mt and !o.complete()) return;
    }
    if (shortOf(w.teams[@intCast(team)], w.teamCost(team, mt)) != null) return;
    for (idle) |id| {
        const e = w.get(id) orelse continue;
        const bt = e.object_type orelse continue;
        if (!canBuild(bt, name) or !bt.movement.canMove() or World.buildsInPlace(bt)) continue;
        if (!w.techAllows(team, name)) return;
        // A base without a mining station takes it (newResourceBase).
        const k = for (b.bases, 0..) |x, i| {
            if (!x.valid) break i;
        } else return;
        if (!newResourceBase(w, b, team, k, mt, ctx)) return;
        _ = buildStation(w, table, b, team, e, mt, name, @intCast(k), ctx);
        return;
    }
}

/// How many of `t` the team has: alive (built or going up), on a
/// construction ship's job, or in a production queue.
fn ownedOrComing(w: *const World, team: i32, t: *const types.ObjectType) u32 {
    var n: u32 = 0;
    for (w.entities.items) |*e| {
        if (!e.alive or e.team != team) continue;
        if (e.object_type == t) n += 1;
        if (e.job) |j| if (j.object_type == t) {
            n += 1;
        };
        for (e.queue) |q| if (q == t) {
            n += 1;
        };
    }
    return n;
}

/// Tactics.colonize: while there are more free planets the team could
/// safely colonise than colony ships on the way, an idle producer that
/// can build one does.
fn colonizeMore(w: *World, table: *types.Table, team: i32, idle: []const u32, ctx: Ctx) void {
    var free: u32 = 0;
    for (w.entities.items) |*p| {
        if (!p.alive) continue;
        const pt = p.object_type orelse continue;
        if (pt.kind != .planet or !pt.colonizable or p.colonized_by >= 0) continue;
        if (w.activeColonizer(p) != 0) continue;
        if (ctx.map) |m| if (m.threatAt(p.position) > 1) continue;
        free += 1;
    }
    if (free == 0) return;
    for (idle) |id| {
        const e = w.get(id) orelse continue;
        const bt = e.object_type orelse continue;
        for (bt.build_items) |item| {
            const name = stem(item);
            const t = table.get(name) catch continue;
            if (t.missing or !t.colony_ship) continue;
            if (ownedOrComing(w, team, t) >= free) return;
            if (!w.techAllows(team, name)) continue;
            if (shortOf(w.teams[@intCast(team)], w.teamCost(team, t)) != null) return;
            _ = w.queueBuild(table, e.id, name) catch continue;
            return;
        }
    }
}

/// Tactics.crew_base: a team the build list keeps waiting on crew (stop 1)
/// that has a starbase's price and as much again to spare has an idle
/// construction ship put up another starbase at its home base: each adds
/// the race's crew rate and maxCrewGain of capacity.
fn crewStarbase(w: *World, table: *types.Table, b: *Building, team: i32, list: []const aip.BuildItem, idle: []const u32, ctx: Ctx) void {
    if (b.stop != 1) return;
    const name, const t = for (list) |item| {
        const x = table.get(stem(item.odf)) catch continue;
        if (!x.missing and x.class_kind == .starbase and !x.movement.canMove()) break .{ stem(item.odf), x };
    } else return;
    if (ownedOrComing(w, team, t) >= max_starbases) return;
    // One at a time.
    for (w.entities.items) |*o| {
        if (!o.alive or o.team != team) continue;
        if (o.job) |j| if (j.object_type == t) return;
        if (o.object_type == t and !o.complete()) return;
    }
    const cost = w.teamCost(team, t);
    var twice = cost;
    twice.dilithium *= 2;
    twice.metal *= 2;
    twice.latinum *= 2;
    twice.biomatter *= 2;
    twice.crew = cost.crew;
    twice.officers = cost.officers;
    if (shortOf(w.teams[@intCast(team)], twice) != null) return;
    if (!w.techAllows(team, name)) return;
    for (idle) |id| {
        const e = w.get(id) orelse continue;
        const bt = e.object_type orelse continue;
        if (!canBuild(bt, name) or !bt.movement.canMove() or World.buildsInPlace(bt)) continue;
        if (buildStation(w, table, b, team, e, t, name, 0, ctx)) return;
    }
}

/// Whether the team has `cost` twice over in its stores (crew and
/// officers once).
fn richFor(w: *const World, team: i32, cost: economy.Resources) bool {
    var twice = cost;
    twice.dilithium *= 2;
    twice.metal *= 2;
    twice.latinum *= 2;
    twice.biomatter *= 2;
    return shortOf(w.teams[@intCast(team)], twice) == null;
}

/// Tactics.extra_yard: the build list waits on a ship no producer is free
/// for (stop 7) while the team has the price of the station that builds
/// it twice over: an idle construction ship puts up another one at home.
fn extraYard(w: *World, table: *types.Table, b: *Building, team: i32, list: []const aip.BuildItem, idle: []const u32, ctx: Ctx) void {
    if (b.stop != 7 or b.stop_at >= list.len) return;
    const ship = stem(list[b.stop_at].odf);
    const st = table.get(ship) catch return;
    if (!st.movement.canMove()) return;
    const name, const t = for (list) |item| {
        const x = table.get(stem(item.odf)) catch continue;
        if (!x.missing and needsConstructor(x) and canBuild(x, ship)) break .{ stem(item.odf), x };
    } else return;
    if (ownedOrComing(w, team, t) >= max_yards) return;
    for (w.entities.items) |*o| {
        if (!o.alive or o.team != team) continue;
        if (o.job) |j| if (j.object_type == t) return;
        if (o.object_type == t and !o.complete()) return;
    }
    if (!richFor(w, team, w.teamCost(team, t)) or !w.techAllows(team, name)) return;
    for (idle) |id| {
        const e = w.get(id) orelse continue;
        const bt = e.object_type orelse continue;
        if (!canBuild(bt, name) or !bt.movement.canMove() or World.buildsInPlace(bt)) continue;
        if (buildStation(w, table, b, team, e, t, name, 0, ctx)) return;
    }
}

/// OpenSA2: collectors mine planets only on order (World.hasKind), and
/// the original's computer player never gives one, so a team that can
/// carry metal but mines it nowhere sends one of its collectors (when
/// it has two or more) to the planet with metal nearest base 0 that is
/// not another team's colony.
fn planetCollector(w: *World, b: *const Building, team: i32) void {
    if (minedResources(w, team)[metal]) return;
    const home: [3]f32 = if (b.bases[0].valid) .{ b.bases[0].x, 0, b.bases[0].z } else return;
    var n: usize = 0;
    var pick: ?*Entity = null;
    var pick_d: f32 = std.math.inf(f32);
    for (w.entities.items) |*e| {
        if (!e.alive or e.team != team or !e.complete()) continue;
        const mn = (e.object_type orelse continue).miner orelse continue;
        if (mn.capacity[metal] <= 0) continue;
        n += 1;
        // An empty one, nearest home.
        if (e.cargo > 0 or e.goal != null) continue;
        const d = World.distance(e.position, home);
        if (d < pick_d) {
            pick_d = d;
            pick = e;
        }
    }
    if (n < 2) return;
    const c = pick orelse return;
    var planet: ?*const Entity = null;
    var best_d: f32 = std.math.inf(f32);
    for (w.entities.items) |*p| {
        if (!p.alive) continue;
        const pt = p.object_type orelse continue;
        const r = pt.resource orelse continue;
        if (pt.kind != .planet or r.amounts[metal] <= 0 or (!r.infinite and p.left[metal] <= 0)) continue;
        if (p.colonized_by >= 0 and p.colonized_by != team) continue;
        if (World.sourceKind(c.object_type.?.miner.?, p) != .metal) continue;
        const d = World.distance(home, p.position);
        if (d < best_d) {
            best_d = d;
            planet = p;
        }
    }
    w.orderMine(c.id, (planet orelse return).id);
}

/// OpenSA2: a planet mining station at the planet with metal nearest
/// base 0, by an idle construction ship that can build one (the list's
/// own one may lie past the elements that are waiting on metal). True
/// when one was ordered or is already under way.
fn planetMetal(w: *World, table: *types.Table, b: *Building, team: i32, idle: []const u32) bool {
    for (w.entities.items) |*o| {
        if (!o.alive or o.team != team) continue;
        if (o.job) |j| if (j.object_type.orbital_multiplier > 0) return true;
    }
    const home: [3]f32 = if (b.bases[0].valid) .{ b.bases[0].x, 0, b.bases[0].z } else return false;
    var planet: ?*const Entity = null;
    var best_d: f32 = std.math.inf(f32);
    for (w.entities.items) |*p| {
        if (!p.alive) continue;
        const pt = p.object_type orelse continue;
        const r = pt.resource orelse continue;
        if (pt.kind != .planet or r.amounts[metal] <= 0 or p.left[metal] <= 0) continue;
        // Not one another team's station already works.
        var taken = false;
        for (w.entities.items) |*o| {
            if (!o.alive or o.extracting != p.id) continue;
            taken = true;
        }
        if (taken) continue;
        const d = World.distance(home, p.position);
        if (d < best_d) {
            best_d = d;
            planet = p;
        }
    }
    const p = planet orelse return false;
    for (idle) |id| {
        const e = w.get(id) orelse continue;
        const bt = e.object_type orelse continue;
        if (!bt.movement.canMove() or World.buildsInPlace(bt)) continue;
        for (bt.build_items) |item| {
            const t = table.get(stem(item)) catch continue;
            if (t.missing or t.orbital_multiplier <= 0 or !w.techAllows(team, stem(item))) continue;
            if (shortOf(w.teams[@intCast(team)], w.teamCost(team, t)) != null) return false;
            // The planet's near side, as the planet bases are placed.
            const dx = home[0] - p.position[0];
            const dz = home[2] - p.position[2];
            const d = @max(@sqrt(dx * dx + dz * dz), 1);
            const off = p.object_type.?.radius * 0.5;
            const site: [3]f32 = .{ p.position[0] + dx / d * off, e.position[1], p.position[2] + dz / d * off };
            w.orderConstruct(table, e.id, stem(item), site) catch continue;
            return true;
        }
    }
    return false;
}

fn addTo(a: *economy.Resources, c: economy.Resources) void {
    a.dilithium += c.dilithium;
    a.metal += c.metal;
    a.latinum += c.latinum;
    a.biomatter += c.biomatter;
    a.crew += c.crew;
    a.officers += c.officers;
}

fn hasShipyard(w: *const World, team: i32) bool {
    for (w.entities.items) |*o| {
        if (!o.alive or o.team != team or !o.complete()) continue;
        if ((o.object_type orelse continue).kind == .shipyard) return true;
    }
    return false;
}

/// Whether one of the team's construction ships can build a planet
/// mining station (one with a `miningMultiplier`).
fn canMinePlanets(w: *const World, table: *types.Table, team: i32) bool {
    for (w.entities.items) |*e| {
        if (!e.alive or e.team != team) continue;
        const bt = e.object_type orelse continue;
        if (!bt.movement.canMove() or World.buildsInPlace(bt)) continue;
        for (bt.build_items) |item| {
            const t = table.get(stem(item)) catch continue;
            if (!t.missing and t.orbital_multiplier > 0 and w.techPossible(team, stem(item))) return true;
        }
    }
    return false;
}

/// The next station towards a recycling station (the recycler, or the
/// first of what it waits on, a few levels down) that the team's
/// construction ships can build; null when the team has one (or one is
/// ordered or going up), or cannot get one.
fn recyclerStep(w: *const World, table: *types.Table, team: i32, total: *economy.Resources) ?*const types.ObjectType {
    for (w.entities.items) |*o| {
        if (!o.alive or o.team != team) continue;
        if (o.object_type) |ot| if (ot.recycler) return null;
        if (o.job) |j| if (j.object_type.recycler) return null;
    }
    for (w.entities.items) |*e| {
        if (!e.alive or e.team != team) continue;
        const bt = e.object_type orelse continue;
        if (!bt.movement.canMove() or World.buildsInPlace(bt)) continue;
        for (bt.build_items) |item| {
            const rt = table.get(stem(item)) catch continue;
            if (rt.missing or !rt.recycler or !w.techPossible(team, stem(item))) continue;
            var want: []const u8 = stem(item);
            total.* = w.teamCost(team, rt);
            var depth: usize = 0;
            while (!w.techAllows(team, want)) : (depth += 1) {
                if (depth == 4) return null;
                want = w.techNeed(team, want) orelse return null;
                const nt = table.get(want) catch return null;
                if (nt != rt) addTo(total, w.teamCost(team, nt));
            }
            const t = table.get(want) catch return null;
            if (t.missing or !canBuild(bt, want)) return null;
            // Not while it is on its way or going up.
            for (w.entities.items) |*o| {
                if (!o.alive or o.team != team) continue;
                if (o.job) |j| if (j.object_type == t) return null;
                if (o.object_type == t and !o.complete()) return null;
            }
            return t;
        }
    }
    return null;
}

/// The cargo kinds (dilithium, latinum, metal, biomatter) left at a
/// moon or field within 1200 of one of the team's mining stations that
/// the station takes.
fn minedResources(w: *const World, team: i32) [4]bool {
    var m: [4]bool = @splat(false);
    for (w.entities.items) |*o| {
        if (!o.alive or o.team != team) continue;
        const ot = o.object_type orelse continue;
        // A collector working a planet: metal while it has some.
        if (ot.miner != null and o.mine_state != .off) if (o.moon) |mid| if (w.getConst(mid)) |p| {
            if (p.object_type != null and p.object_type.?.kind == .planet and p.left[metal] > 0) m[metal] = true;
        };
        // A planet mining station: metal while its planet has some.
        if (ot.orbital_multiplier > 0) {
            if (o.extracting != 0) if (w.getConst(o.extracting)) |p| {
                if (p.left[metal] > 0) m[metal] = true;
            };
            if (!o.complete()) m[metal] = true;
            continue;
        }
        if (ot.kind != .mining) continue;
        for (w.entities.items) |*e| {
            if (!e.alive) continue;
            const et = e.object_type orelse continue;
            const r = et.resource orelse continue;
            // Planets are colonised, not mined.
            if (et.kind == .planet) continue;
            if (World.distance(o.position, e.position) >= 1200) continue;
            for (r.amounts, e.left, 0..) |amt, left, c| {
                if (amt > 0 and left > 0 and ot.dock_rates[c] > 0) m[c] = true;
            }
        }
    }
    return m;
}

/// Try_To_Start_New_Resource_Base (0x41dd30): base `k` at the best
/// resource the station can take that no base has yet.
fn newResourceBase(w: *const World, b: *Building, team: i32, k: usize, st: *const types.ObjectType, ctx: Ctx) bool {
    const home = if (b.bases[0].valid) [3]f32{ b.bases[0].x, 0, b.bases[0].z } else return false;
    var best: ?*const Entity = null;
    var best_p: f32 = -std.math.inf(f32);
    const mined = minedResources(w, team);
    for (w.entities.items) |*e| {
        if (!e.alive) continue;
        const t = e.object_type orelse continue;
        const r = t.resource orelse continue;
        if (t.kind == .planet) continue;
        var takes = false;
        for (r.amounts, e.left, 0..) |amt, left, c| {
            if (amt > 0 and left > 0 and st.dock_rates[c] > 0) takes = true;
        }
        if (!takes) continue;
        var taken = false;
        for (b.bases) |x| if (x.valid and x.anchor == e.id) {
            taken = true;
        };
        if (taken) continue;
        // Not one an enemy already mines.
        var enemy = false;
        for (w.entities.items) |*o| {
            if (!o.alive or o.team == team or o.team <= 0) continue;
            const ot = o.object_type orelse continue;
            if (ot.kind != .mining) continue;
            if (World.distance(o.position, e.position) < 1200) enemy = true;
        }
        if (enemy) continue;
        const p = resourcePriority(st, e, home, ctx, mined);
        if (p > best_p) {
            best_p = p;
            best = e;
        }
    }
    found(b, k, best orelse return false);
    return true;
}

/// AI_Base_Building::IsLocationSafe (0x41e2d0): a base is safe while its
/// danger is under 3 (50 for base 0), or not more than twice that of the
/// safest resource on the map.
fn locationSafe(w: *const World, m: *const strategic.Map, b: *const Building, k: usize) bool {
    const base = b.bases[k];
    if (!base.valid) return false;
    const limit: f32 = if (k == 0) 50 else 3;
    if (@abs(base.danger) < limit) return true;
    var best: f32 = -1e6;
    var any = false;
    for (w.entities.items) |*e| {
        if (!e.alive) continue;
        const t = e.object_type orelse continue;
        if (t.resource == null) continue;
        any = true;
        best = @max(best, m.danger(e.position));
    }
    const ratio = if (any and best != 0) base.danger / best else base.danger;
    return @abs(ratio) <= 2;
}

/// Build_Generic_Station: picks the base and the spot, and orders the
/// construction ship there.
fn buildStation(w: *World, table: *types.Table, b: *Building, team: i32, rig: *Entity, t: *const types.ObjectType, name: []const u8, base_in: i32, ctx: Ctx) bool {
    // Bases that are no longer safe are given up.
    if (ctx.map) |m| for (&b.bases, 0..) |*x, i| {
        if (!x.valid) continue;
        x.danger = m.danger(.{ x.x, 0, x.z });
        if (!locationSafe(w, m, b, i)) x.* = .{};
    };
    // Base 0 is the starbase nearest the rig.
    if (!b.bases[0].valid) if (starbaseNear(w, team, rig.position)) |sb| found(b, 0, sb);
    var k: usize = @intCast(std.math.clamp(base_in, 0, max_bases - 1));
    // A mining station wants a base without one.
    if (t.kind == .mining and b.bases[k].valid and hasMiningStation(w, b, team, k)) {
        k = for (b.bases, 0..) |x, i| {
            if (!x.valid) break i;
        } else max_bases - 1;
    }
    // OpenSA2 computer players: a mining station that can take a resource
    // the team mines nowhere opens a new base for it, rather than going
    // back to a site that has run dry of it.
    if (t.kind == .mining and ctx.style == .opensa2) {
        const mined = minedResources(w, team);
        var lacks = false;
        for (t.dock_rates, 0..) |r, c| {
            if (r > 0 and !mined[c]) lacks = true;
        }
        if (lacks) for (b.bases, 0..) |x, i| if (!x.valid) {
            if (newResourceBase(w, b, team, i, t, ctx)) k = i;
            break;
        };
    }
    if (!b.bases[k].valid) {
        // Start_A_New_Base_If_Necessary.
        if (t.kind == .mining) {
            if (!newResourceBase(w, b, team, k, t, ctx)) k = 0;
        } else k = 0;
    }
    if (!b.bases[k].valid) {
        found(b, 0, rig);
        k = 0;
    }
    // Planet bases go on the best planet with what they take.
    if (t.planet_base) {
        const site = bestPlanetSite(w, team, t, .{ b.bases[0].x, rig.position[1], b.bases[0].z }) orelse return false;
        w.orderConstruct(table, rig.id, name, site) catch return false;
        return true;
    }
    var grid = (w.placementGrid(w.gpa) catch return false) orelse {
        w.orderConstruct(table, rig.id, name, .{ b.bases[k].x, rig.position[1], b.bases[k].z }) catch return false;
        return true;
    };
    defer grid.deinit();
    const site = spiralSpot(w, &grid, t, b.bases[k], rig) orelse
        (if (ctx.style == .opensa2) otherSpot(w, &grid, t, team, b.bases[k], rig) else null) orelse return false;
    w.orderConstruct(table, rig.id, name, site) catch return false;
    return true;
}

/// The first spot of the square spiral (rings of 65-unit steps, up to
/// 1000 spots) around the base centre where the station fits and that
/// is on the map (MAP_EDGE_BUFFER from the edge).
fn spiralSpot(w: *const World, grid: *const placement.Grid, t: *const types.ObjectType, base: Base, rig: *const Entity) ?[3]f32 {
    const step: f32 = 65;
    // MAP_EDGE_BUFFER (100), as the placement grid uses it.
    const edge: f32 = 100;
    const bounds = w.bounds;
    var tried: usize = 0;
    var ring: i32 = 0;
    while (tried < 1000) : (ring += 1) {
        var dz: i32 = -ring;
        while (dz <= ring) : (dz += 1) {
            var dx: i32 = -ring;
            while (dx <= ring) : (dx += 1) {
                // Only the ring's border.
                if (@abs(dx) != ring and @abs(dz) != ring) continue;
                tried += 1;
                if (tried > 1000) return null;
                const p: [3]f32 = .{ base.x + @as(f32, @floatFromInt(dx)) * step, rig.position[1], base.z + @as(f32, @floatFromInt(dz)) * step };
                if (bounds) |bb| if (p[0] < bb[0][0] + edge or p[0] > bb[1][0] - edge or p[2] < bb[0][2] + edge or p[2] > bb[1][2] - edge) continue;
                if (w.canPlace(grid, t, p, rig.id)) return p;
            }
        }
    }
    return null;
}

/// OpenSA2 computer players, when the base has no room: the spiral
/// around the team's other stations, nearest the base first (up to 4).
fn otherSpot(w: *const World, grid: *const placement.Grid, t: *const types.ObjectType, team: i32, base: Base, rig: *const Entity) ?[3]f32 {
    var tried: [4]u32 = @splat(0);
    for (&tried) |*slot| {
        var best: ?*const Entity = null;
        var best_d: f32 = std.math.inf(f32);
        for (w.entities.items) |*o| {
            if (!o.alive or o.team != team or !o.complete() or o.id == base.anchor) continue;
            const ot = o.object_type orelse continue;
            if (ot.movement.canMove() or ot.kind == .planet) continue;
            if (std.mem.indexOfScalar(u32, &tried, o.id) != null) continue;
            const dx = o.position[0] - base.x;
            const dz = o.position[2] - base.z;
            const d = dx * dx + dz * dz;
            if (d < best_d) {
                best_d = d;
                best = o;
            }
        }
        const o = best orelse return null;
        slot.* = o.id;
        if (spiralSpot(w, grid, t, .{ .valid = true, .x = o.position[0], .z = o.position[2] }, rig)) |p| return p;
    }
    return null;
}

/// Get_Best_Planet (0x41e0e0): the nearest planet holding what the base
/// takes, with room for a base; the point to click on it.
fn bestPlanetSite(w: *World, team: i32, t: *const types.ObjectType, from: [3]f32) ?[3]f32 {
    _ = team;
    var best: ?[3]f32 = null;
    var best_d: f32 = std.math.inf(f32);
    for (w.entities.items) |*e| {
        if (!e.alive) continue;
        const pt = e.object_type orelse continue;
        const r = pt.resource orelse continue;
        if (pt.kind != .planet) continue;
        var takes = false;
        for (r.amounts, 0..) |amt, c| {
            if (amt > 0 and (t.dock_rates[c] > 0 or c == @backingInt(types.Cargo.metal))) takes = true;
        }
        if (!takes) continue;
        const ps = w.planetBaseSite(e.position, from) orelse continue;
        if (!ps.ok or ps.planet != e.id) continue;
        const d = World.distance(from, e.position);
        if (d < best_d) {
            best_d = d;
            const dx = from[0] - e.position[0];
            const dz = from[2] - e.position[2];
            const dd = @max(@sqrt(dx * dx + dz * dz), 1);
            const off = pt.radius * 0.5;
            best = .{ e.position[0] + dx / dd * off, e.position[1], e.position[2] + dz / dd * off };
        }
    }
    return best;
}

const testing = std.testing;
const odf = @import("../formats/odf.zig");

fn countOf(w: *const World, team: i32, name: []const u8) usize {
    var n: usize = 0;
    for (w.entities.items) |e| {
        if (!e.alive or e.team != team) continue;
        if (std.mem.eql(u8, e.odf, name)) n += 1;
        for (e.queue) |q| if (q) |qt| {
            if (std.mem.eql(u8, qt.odf, name)) n += 1;
        };
        if (e.job) |j| if (j.station == null and std.mem.eql(u8, j.object_type.odf, name)) {
            n += 1;
        };
    }
    return n;
}

test "aibuild: the walk stops at the first element it cannot afford, and build_max ends an element" {
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    const items = [_][]const u8{ "scout", "big" };
    const scout: types.ObjectType = .{ .odf = "scout", .kind = .ship, .max_health = 50, .build_time = 1, .costs = .{ .dilithium = 100 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const big: types.ObjectType = .{ .odf = "big", .kind = .ship, .max_health = 50, .build_time = 1, .costs = .{ .dilithium = 5000 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const yard: types.ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 500, .build_items = &items };
    for ([_]*const types.ObjectType{ &scout, &big, &yard }) |t| try table.map.put(table.arena.allocator(), t.odf, @constCast(t));
    var w = World.init(testing.allocator, 9);
    defer w.deinit();
    w.table = &table;
    w.setStartingResources(.{ .dilithium = 1000 });
    _ = try w.spawn(world_mod.makeEntity(&yard, 1, .{ 0, 0, 0 }, 0, "y1"));
    _ = try w.spawn(world_mod.makeEntity(&yard, 1, .{ 800, 0, 0 }, 0, "y2"));
    var b: Building = .{};
    // "big" cannot be paid for, so the scout after it waits.
    const blocked = [_]aip.BuildItem{ .{ .odf = "scout", .count = 1 }, .{ .odf = "big", .count = 1 }, .{ .odf = "scout", .count = 2 } };
    update(&w, &table, &b, 1, &blocked, "a", null, null, .original, .{});
    try testing.expectEqual(@as(usize, 1), countOf(&w, 1, "scout"));
    try testing.expectEqual(@as(usize, 0), countOf(&w, 1, "big"));
    // Counts add up over the list: the first element is met by the scout
    // there is, the second orders one more.
    var b2: Building = .{};
    const more = [_]aip.BuildItem{ .{ .odf = "scout", .count = 1 }, .{ .odf = "scout", .count = 1 } };
    update(&w, &table, &b2, 1, &more, "b", null, null, .original, .{});
    try testing.expectEqual(@as(usize, 2), countOf(&w, 1, "scout"));
    try testing.expectEqual(@as(u16, 0), b2.built[0]);
    try testing.expectEqual(@as(u16, 1), b2.built[1]);
    // A build_max of 1: one order and the element is done, though it
    // wants five; the walk goes on to the next, which still counts the
    // five wanted before it and orders again.
    _ = try w.spawn(world_mod.makeEntity(&yard, 1, .{ 1600, 0, 0 }, 0, "y3"));
    _ = try w.spawn(world_mod.makeEntity(&yard, 1, .{ 2400, 0, 0 }, 0, "y4"));
    var b3: Building = .{};
    const capped = [_]aip.BuildItem{ .{ .odf = "scout", .count = 5, .build_max = 1 }, .{ .odf = "scout", .count = 1 } };
    update(&w, &table, &b3, 1, &capped, "c", null, null, .original, .{});
    try testing.expectEqual(@as(usize, 4), countOf(&w, 1, "scout"));
    try testing.expectEqual(@as(u16, 1), b3.built[0]);
}

test "aibuild: OpenSA2 players go on past an element the tech tree does not allow yet" {
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tree: @import("../formats/tt.zig").TechTree = .{};
    // The scout needs a yard the team has not got (a lost starting scout).
    try @import("../formats/tt.zig").parse(arena_state.allocator(), &tree, "t.tt", "scout.odf 1 yard2.odf\n", null);
    const items = [_][]const u8{ "scout", "cutter" };
    const mv: types.Movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 };
    const scout: types.ObjectType = .{ .odf = "scout", .kind = .ship, .max_health = 50, .build_time = 1, .costs = .{ .dilithium = 100 }, .movement = mv };
    const cutter: types.ObjectType = .{ .odf = "cutter", .kind = .ship, .max_health = 50, .build_time = 1, .costs = .{ .dilithium = 100 }, .movement = mv };
    const yard: types.ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 500, .build_items = &items };
    for ([_]*const types.ObjectType{ &scout, &cutter, &yard }) |t| try table.map.put(table.arena.allocator(), t.odf, @constCast(t));
    const list = [_]aip.BuildItem{ .{ .odf = "scout", .count = 1 }, .{ .odf = "cutter", .count = 1 } };
    for ([_]Style{ .original, .opensa2 }) |style| {
        var w = World.init(testing.allocator, 9);
        defer w.deinit();
        w.table = &table;
        w.tech = &tree;
        w.setStartingResources(.{ .dilithium = 1000 });
        _ = try w.spawn(world_mod.makeEntity(&yard, 1, .{ 0, 0, 0 }, 0, "y"));
        var b: Building = .{};
        update(&w, &table, &b, 1, &list, "a", null, null, style, .{});
        try testing.expectEqual(@as(usize, 0), countOf(&w, 1, "scout"));
        // The original waits on the scout; ours builds the cutter.
        try testing.expectEqual(@as(usize, if (style == .opensa2) 1 else 0), countOf(&w, 1, "cutter"));
    }
}


test "aibuild: OpenSA2 players go on past what needs latinum they cannot earn" {
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    const items = [_][]const u8{ "pod", "scout" };
    const pod: types.ObjectType = .{ .odf = "pod", .kind = .ship, .max_health = 50, .build_time = 1, .costs = .{ .latinum = 450 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const scout: types.ObjectType = .{ .odf = "scout", .kind = .ship, .max_health = 50, .build_time = 1, .costs = .{ .dilithium = 100 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const yard: types.ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 500, .build_items = &items };
    const trader: types.ObjectType = .{ .odf = "trader", .kind = .trading_station, .max_health = 500 };
    for ([_]*const types.ObjectType{ &pod, &scout, &yard, &trader }) |t| try table.map.put(table.arena.allocator(), t.odf, @constCast(t));
    var w = World.init(testing.allocator, 9);
    defer w.deinit();
    w.table = &table;
    w.setStartingResources(.{ .dilithium = 1000, .latinum = 75 });
    _ = try w.spawn(world_mod.makeEntity(&yard, 1, .{ 0, 0, 0 }, 0, "y1"));
    _ = try w.spawn(world_mod.makeEntity(&yard, 1, .{ 800, 0, 0 }, 0, "y2"));
    const list = [_]aip.BuildItem{ .{ .odf = "pod", .count = 1 }, .{ .odf = "scout", .count = 1 } };
    // The original waits on the latinum for good.
    var b0: Building = .{};
    update(&w, &table, &b0, 1, &list, "a", null, null, .original, .{});
    try testing.expectEqual(@as(usize, 0), countOf(&w, 1, "scout"));
    // OpenSA2 with no way to earn latinum goes on to the scout.
    var b1: Building = .{};
    update(&w, &table, &b1, 1, &list, "b", null, null, .opensa2, .{});
    try testing.expectEqual(@as(usize, 1), countOf(&w, 1, "scout"));
    // With a trading station it waits for the latinum instead.
    _ = try w.spawn(world_mod.makeEntity(&trader, 1, .{ 1600, 0, 0 }, 0, "t1"));
    var b2: Building = .{};
    const two = [_]aip.BuildItem{ .{ .odf = "pod", .count = 1 }, .{ .odf = "scout", .count = 2 } };
    update(&w, &table, &b2, 1, &two, "c", null, null, .opensa2, .{});
    try testing.expectEqual(@as(usize, 1), countOf(&w, 1, "scout"));
    try testing.expectEqual(@as(u8, 4), b2.stop);
    // 1000 dilithium is under the reserve: nothing sold yet.
    try testing.expectApproxEqAbs(@as(f32, 75), w.teams[1].latinum, 0.01);
    // With dilithium to spare it sells 600 for 420 latinum, enough for
    // the pod, and keeps the rest.
    w.teams[1].dilithium = 3000;
    var b3: Building = .{};
    update(&w, &table, &b3, 1, &two, "d", null, null, .opensa2, .{});
    try testing.expectApproxEqAbs(@as(f32, 2400), w.teams[1].dilithium, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 495), w.teams[1].latinum, 0.01);
    // The next walk pays for the pod.
    var b4: Building = .{};
    update(&w, &table, &b4, 1, &two, "e", null, null, .opensa2, .{});
    try testing.expectEqual(@as(usize, 1), countOf(&w, 1, "pod"));
}
test "aibuild: OpenSA2 players hold back a mining station's price only when they have none" {
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    const items = [_][]const u8{"cutter"};
    const cutter: types.ObjectType = .{ .odf = "cutter", .kind = .ship, .max_health = 50, .build_time = 1, .costs = .{ .dilithium = 800 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const mine: types.ObjectType = .{ .odf = "mine", .kind = .mining, .max_health = 500, .costs = .{ .dilithium = 400 } };
    const yard: types.ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 500, .build_items = &items };
    for ([_]*const types.ObjectType{ &cutter, &mine, &yard }) |t| try table.map.put(table.arena.allocator(), t.odf, @constCast(t));
    // The mining element is met (count 0); the cutter after it costs 800
    // of the 1000 there is, which leaves less than the station's 400.
    const list = [_]aip.BuildItem{ .{ .odf = "mine", .count = 0 }, .{ .odf = "cutter", .count = 1 } };
    for ([_]bool{ false, true }) |has_mine| {
        var w = World.init(testing.allocator, 9);
        defer w.deinit();
        w.table = &table;
        w.setStartingResources(.{ .dilithium = 1000 });
        _ = try w.spawn(world_mod.makeEntity(&yard, 1, .{ 0, 0, 0 }, 0, "y"));
        if (has_mine) _ = try w.spawn(world_mod.makeEntity(&mine, 1, .{ 3000, 0, 0 }, 0, "m"));
        var b: Building = .{};
        update(&w, &table, &b, 1, &list, "a", null, null, .opensa2, .{});
        try testing.expectEqual(@as(usize, if (has_mine) 1 else 0), countOf(&w, 1, "cutter"));
    }
}

test "aibuild: a station goes to the first free spot of the spiral around the starbase" {
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    const con_items = [_][]const u8{"yard"};
    const con: types.ObjectType = .{ .odf = "con", .kind = .ship, .max_health = 100, .build_time = 1, .build_items = &con_items, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const yard: types.ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 500, .build_time = 1, .costs = .{ .dilithium = 100 } };
    const base: types.ObjectType = .{ .odf = "base", .kind = .starbase, .max_health = 500 };
    for ([_]*const types.ObjectType{ &con, &yard, &base }) |t| try table.map.put(table.arena.allocator(), t.odf, @constCast(t));
    var w = World.init(testing.allocator, 9);
    defer w.deinit();
    w.table = &table;
    w.setStartingResources(.{ .dilithium = 1000 });
    _ = try w.spawn(world_mod.makeEntity(&base, 1, .{ 100, 0, 200 }, 0, "b"));
    const rig = try w.spawn(world_mod.makeEntity(&con, 1, .{ 900, 0, 200 }, 0, "c"));
    var b: Building = .{};
    const list = [_]aip.BuildItem{.{ .odf = "yard", .count = 1 }};
    update(&w, &table, &b, 1, &list, "a", null, null, .original, .{});
    try testing.expect(b.bases[0].valid);
    try testing.expectEqual(@as(f32, 100), b.bases[0].x);
    const j = w.get(rig).?.job orelse return error.TestUnexpectedResult;
    // On the 65-unit grid around the base centre.
    const fx = (j.site[0] - 100) / 65;
    const fz = (j.site[2] - 200) / 65;
    try testing.expectEqual(@round(fx), fx);
    try testing.expectEqual(@round(fz), fz);
}

test "aibuild: Tactics.extra_yard puts up another shipyard when the list waits on a busy one" {
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    const con_items = [_][]const u8{"yard"};
    const yard_items = [_][]const u8{"cutter"};
    const mv: types.Movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 };
    const con: types.ObjectType = .{ .odf = "con", .kind = .ship, .max_health = 100, .build_time = 1, .build_items = &con_items, .movement = mv };
    const yard: types.ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 500, .build_time = 1, .build_items = &yard_items, .costs = .{ .dilithium = 100 } };
    const cutter: types.ObjectType = .{ .odf = "cutter", .kind = .ship, .max_health = 50, .build_time = 100, .costs = .{ .dilithium = 10 }, .movement = mv };
    const base: types.ObjectType = .{ .odf = "base", .kind = .starbase, .max_health = 500 };
    for ([_]*const types.ObjectType{ &con, &yard, &cutter, &base }) |t| try table.map.put(table.arena.allocator(), t.odf, @constCast(t));
    const list = [_]aip.BuildItem{ .{ .odf = "yard", .count = 1 }, .{ .odf = "cutter", .count = 3 } };
    for ([_]bool{ false, true }) |on| {
        var w = World.init(testing.allocator, 9);
        defer w.deinit();
        w.table = &table;
        w.setStartingResources(.{ .dilithium = 1000 });
        _ = try w.spawn(world_mod.makeEntity(&base, 1, .{ 100, 0, 200 }, 0, "b"));
        const rig = try w.spawn(world_mod.makeEntity(&con, 1, .{ 900, 0, 200 }, 0, "c"));
        const yard_id = try w.spawn(world_mod.makeEntity(&yard, 1, .{ 100, 0, 600 }, 0, "y"));
        var b: Building = .{};
        // The yard takes one cutter; the other two wait on it (stop 7).
        update(&w, &table, &b, 1, &list, "a", null, null, .opensa2, .{ .extra_yard = on });
        try testing.expectEqual(@as(usize, 1), w.get(yard_id).?.queueLen());
        try testing.expectEqual(@as(u8, 7), b.stop);
        const job = w.get(rig).?.job;
        if (on) {
            try testing.expect(job != null and job.?.object_type == &yard);
        } else try testing.expect(job == null);
    }
}
