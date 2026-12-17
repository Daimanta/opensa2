//! Ferengi traders and salvage. World's methods for this live here; World
//! (world.zig) names each, so they are called as world.method() as before.

const std = @import("std");
const world = @import("world.zig");
const World = world.World;
const fmath = @import("fmath.zig");
const types = @import("types.zig");
const economy = @import("economy.zig");
const nav = @import("nav.zig");
const Entity = world.Entity;
const Ferengi = world.Ferengi;
const FerengiTrade = world.FerengiTrade;
const NebulaFx = world.NebulaFx;
const dt = world.dt;
const ferengi_interval = world.ferengi_interval;
const ferengi_station_interval = world.ferengi_station_interval;
const ferengi_trader_home_reach = world.ferengi_trader_home_reach;
const makeEntity = world.makeEntity;
const max_scavengers = world.max_scavengers;
const salvage_home_reach = world.salvage_home_reach;
const salvage_look_ticks = world.salvage_look_ticks;
const scavenger_odf = world.scavenger_odf;
const trader_odf = world.trader_odf;
const cargoProfit = World.cargoProfit;
const distance = World.distance;
const isTradingStation = World.isTradingStation;
const maxCrew = World.maxCrew;
const nearest = World.nearest;
const order = World.order;
const radiusOf = World.radiusOf;

/// AIFerengi::mProcessMarauders, every `ferengi_interval`: while
/// scavengers still waiting (team 0) are fewer than the playing teams,
/// sends one more from off the map (zferscav.odf), whether or not
/// anything is derelict yet.
pub fn updateFerengi(self: *World) void {
    const f = &self.ferengi;
    if (!f.allowed) return;
    if (f.countdown > 0) {
        f.countdown -= dt;
        return;
    }
    f.countdown = ferengi_interval;
    // mProcessTraders first, then mProcessMarauders.
    if (f.can_trade) self.processFerengiTraders();
    if (!f.can_steal or f.budget == 0) return;
    var total: usize = 0;
    var waiting: usize = 0;
    for (self.entities.items) |*o| if (o.alive and o.salvage != null) {
        total += 1;
        if (o.team == 0) waiting += 1;
    };
    for (self.spawned.items) |*o| if (o.salvage != null) {
        total += 1;
        waiting += 1;
    };
    if (total > max_scavengers) return;
    var teams: usize = 0;
    for (self.active[1..]) |a| {
        if (a) teams += 1;
    }
    if (waiting >= teams) return;
    const table = self.table orelse return;
    const t = table.get(scavenger_odf) catch return;
    if (t.missing) return;
    const b = self.bounds orelse return;
    f.budget -= 1;
    const at = self.offMapPoint(b);
    const centre: [3]f32 = .{ (b[0][0] + b[1][0]) / 2, 0, (b[0][2] + b[1][2]) / 2 };
    var e = makeEntity(t, 0, at, fmath.atan2(centre[0] - at[0], centre[2] - at[2]), "");
    e.salvage = .{ .home = at };
    self.spawned.append(self.gpa, e) catch {};
}

/// AIFerengi::mProcessTraders: two Ferengi cargo ships per trading
/// station on the map (any team's). Missing ones come in at random
/// off-map spots; extra ones not on a run are taken away.
pub fn processFerengiTraders(self: *World) void {
    var stations: usize = 0;
    var traders: usize = 0;
    for (self.entities.items) |*o| {
        if (!o.alive) continue;
        if (isTradingStation(o)) stations += 1;
        if (o.team == 0 and o.ferengi_trade != null) traders += 1;
    }
    for (self.spawned.items) |*o| if (o.ferengi_trade != null) {
        traders += 1;
    };
    const want = 2 * stations;
    if (traders < want) {
        const table = self.table orelse return;
        const t = table.get(trader_odf) catch return;
        if (t.missing) return;
        const b = self.bounds orelse return;
        const centre: [3]f32 = .{ (b[0][0] + b[1][0]) / 2, 0, (b[0][2] + b[1][2]) / 2 };
        for (0..want - traders) |_| {
            const at = self.offMapPoint(b);
            var e = makeEntity(t, 0, at, fmath.atan2(centre[0] - at[0], centre[2] - at[2]), "");
            e.ferengi_trade = .{ .home = at };
            self.spawned.append(self.gpa, e) catch {};
        }
    } else if (traders > want) {
        var extra = traders - want;
        for (self.entities.items) |*o| {
            if (extra == 0) break;
            if (!o.alive or o.team != 0) continue;
            const ft = o.ferengi_trade orelse continue;
            if (ft.leg != .idle) continue;
            o.alive = false;
            o.recycled = true;
            extra -= 1;
        }
    }
}

/// TraderProcess: an idle Ferengi cargo ship takes trade goods (loaded
/// at its off-map home, so they pay by that distance) to a trading
/// station due a visit, unloads them there at the station's rate (the
/// station's team keeps its percentTradeProfit share of the profit),
/// then goes home, where it is mended and waits again.
pub fn updateFerengiTrade(self: *World, e: *Entity) void {
    const ft = if (e.ferengi_trade) |*x| x else return;
    if (e.team != 0) {
        e.ferengi_trade = null;
        return;
    }
    e.force_onto_map = false;
    const now = @as(f32, @floatFromInt(self.tick)) * dt;
    switch (ft.leg) {
        .idle => {
            if (e.goal != null) return;
            if (!self.ferengi.can_trade) return;
            const st = self.stationNeedingFerengi(now) orelse return;
            st.ferengi_trader = e.id;
            ft.station = st.id;
            ft.amount = if (e.object_type) |t| t.trade_capacity else 500;
            ft.leg = .to_station;
        },
        .to_station => {
            const st = self.get(ft.station) orelse return self.ferengiGoHome(e, ft);
            if (!st.alive or !isTradingStation(st) or st.crewless()) return self.ferengiGoHome(e, ft);
            const reach = radiusOf(st) + radiusOf(e) + 100;
            if (distance(e.position, st.position) > reach) {
                if (e.goal == null or distance(e.goal.?, st.position) > 60) self.steer(e, st.position);
                return;
            }
            self.clearGoal(e);
            e.speed = 0;
            ft.leg = .unloading;
        },
        .unloading => {
            const st = self.get(ft.station) orelse return self.ferengiGoHome(e, ft);
            if (!st.alive or !isTradingStation(st)) return self.ferengiGoHome(e, ft);
            const rate = (if (st.object_type) |t| t.cargo_transfer_rate else 50) * dt;
            ft.amount -= @min(rate, ft.amount);
            if (ft.amount > 0) return;
            // Docked and empty (TradingStation::SimDock with a team-0
            // ship): the visit counts from now.
            st.ferengi_visited = now;
            st.ferengi_trader = 0;
            const profit = cargoProfitFrom(ft.home, e.team, st);
            const share = profit * (if (st.object_type) |t| t.trade_profit_percent else 15) * 0.01;
            if (self.teamResources(st.team)) |r| r.latinum += share;
            self.ferengiGoHome(e, ft);
        },
        .to_home => {
            if (distance(e.position, ft.home) < ferengi_trader_home_reach) {
                self.clearGoal(e);
                e.speed = 0;
                if (e.object_type) |t| e.health = t.max_health;
                e.crew = maxCrew(e);
                ft.amount = 0;
                ft.leg = .idle;
                return;
            }
            if (e.goal == null) self.steer(e, ft.home);
        },
    }
}

pub fn ferengiGoHome(self: *World, e: *Entity, ft: *FerengiTrade) void {
    if (self.get(ft.station)) |st| if (st.ferengi_trader == e.id) {
        st.ferengi_trader = 0;
    };
    ft.station = 0;
    ft.leg = .to_home;
    self.steer(e, ft.home);
}

/// TraderProcess::mTradingStationNeedsFerengi: the first trading
/// station, not derelict, with no trader on its way, last visited more
/// than the interval ago.
pub fn stationNeedingFerengi(self: *World, now: f32) ?*Entity {
    for (self.entities.items) |*o| {
        if (!o.alive or !isTradingStation(o) or o.crewless()) continue;
        if (o.ferengi_trader != 0) if (self.get(o.ferengi_trader)) |t| if (t.alive) continue;
        if (now - o.ferengi_visited > ferengi_station_interval) return o;
    }
    return null;
}

/// Trade goods' profit for goods loaded at `from` by a ship of
/// `team`, delivered to `to` (as cargoProfit).
pub fn cargoProfitFrom(from: [3]f32, team: i32, to: *const Entity) f32 {
    const d = distance(from, to.position);
    var p = @floor(d * 0.1 + 0.5);
    if (d < 1300) {
        p *= 0.1;
    } else if (d < 3200) p *= 0.2;
    if (team == to.team) p *= 0.1;
    return p;
}

/// AIFerengi::sPickRandomOffMapLocation: 500 past the left or right
/// edge at a random z, or 400 past the near or far edge at a random x.
pub fn offMapPoint(self: *World, b: [2][3]f32) [3]f32 {
    const r = self.rng.random();
    const x = b[0][0] + r.float(f32) * (b[1][0] - b[0][0]);
    const z = b[0][2] + r.float(f32) * (b[1][2] - b[0][2]);
    return switch (r.uintLessThan(u8, 4)) {
        0 => .{ b[0][0] - 500, 0, z },
        1 => .{ x, 0, b[0][2] - 400 },
        2 => .{ b[1][0] + 500, 0, z },
        else => .{ x, 0, b[1][2] + 400 },
    };
}

/// Straight there, no path: a scavenger flies in and out across the
/// map's edge, where the nav grid does not reach.
pub fn steer(self: *World, e: *Entity, to: [3]f32) void {
    if (e.goal) |g| if (distance(g, to) < 1) return;
    self.clearGoal(e);
    e.goal = to;
    e.target = to;
}

pub fn tractorRange(e: *const Entity) f32 {
    for (e.specials()) |sp| if (sp.kind == .hold) return if (sp.range > 0) sp.range else 200;
    return 200;
}

/// Whether `t` is a derelict a scavenger may take
/// (SalvageProcess::FindClosestDerelict): crewless, not a station,
/// owned by a team in the game, not already towed.
pub fn salvageable(self: *const World, t: *const Entity, by: u32) bool {
    const ot = t.object_type orelse return false;
    if (!t.alive or !t.crewless() or types.isStation(ot.kind)) return false;
    if (t.team <= 0 or t.team >= economy.max_teams or !self.active[@intCast(t.team)]) return false;
    for (self.entities.items) |*o| if (o.alive and o.id != by) if (o.salvage) |s| {
        if (s.towing and s.target == t.id) return false;
    };
    return true;
}

/// A scavenger's turn (SalvageProcess). Captured, or with stealing
/// switched off, it is an ordinary ship.
/// - Waiting: every 5 s it picks the nearest derelict on the map.
/// - On the way: it turns back if the derelict is gone, crewed again or
///   in a nebula that hides it, if its own health is below 25%, or if
///   another scavenger after the same craft is nearer.
/// - In tractor range it takes hold and tows it home; a second order
///   home without getting there picks a new spot off the map.
/// - Home: the derelict is gone for good ("Salvaged by Ferengi") and
///   the scavenger's health and crew are full again.
pub fn updateSalvage(self: *World, e: *Entity) void {
    const s = if (e.salvage) |*x| x else return;
    if (e.team != 0 or !self.ferengi.can_steal) {
        s.target = null;
        s.towing = false;
        return;
    }
    e.force_onto_map = false;
    if (s.towing) {
        const t = self.get(s.target orelse 0) orelse {
            s.towing = false;
            s.target = null;
            return;
        };
        if (!t.alive or !t.crewless()) {
            s.towing = false;
            s.target = null;
            self.steer(e, s.home);
            return;
        }
        t.force_onto_map = false;
        t.position = .{ e.position[0] + s.tow_offset[0], e.position[1] + s.tow_offset[1], e.position[2] + s.tow_offset[2] };
        t.speed = e.speed;
        if (distance(e.position, s.home) < salvage_home_reach) {
            self.salvaged(t);
            s.towing = false;
            s.target = null;
            s.sent_home = false;
            self.clearGoal(e);
            if (e.object_type) |et| e.health = et.max_health;
            e.crew = maxCrew(e);
            return;
        }
        if (e.goal == null) {
            if (s.sent_home) if (self.bounds) |b| {
                s.home = self.offMapPoint(b);
            };
            s.sent_home = true;
            self.steer(e, s.home);
        }
        return;
    }
    if (s.target) |tid| {
        const t = self.get(tid);
        var keep = t != null and self.salvageable(t.?, e.id) and t.?.nebula & NebulaFx.hidden == 0;
        if (e.object_type) |et| if (et.max_health > 0 and e.health < et.max_health * 0.25) {
            keep = false;
        };
        if (keep) for (self.entities.items) |*o| if (o.alive and o.id != e.id and o.team == 0) if (o.salvage) |os| {
            if (os.target == tid and !os.towing and distance(o.position, t.?.position) < distance(e.position, t.?.position)) keep = false;
        };
        if (!keep) {
            s.target = null;
            self.steer(e, s.home);
            return;
        }
        const d = t.?;
        if (distance(e.position, d.position) <= tractorRange(e)) {
            s.towing = true;
            s.sent_home = true;
            self.towed.append(self.gpa, d.id) catch {};
            s.tow_offset = .{ d.position[0] - e.position[0], d.position[1] - e.position[1], d.position[2] - e.position[2] };
            self.steer(e, s.home);
            return;
        }
        self.steer(e, d.position);
        return;
    }
    if (e.goal != null or self.tick < s.next_look) return;
    s.next_look = self.tick + salvage_look_ticks;
    var best: ?*Entity = null;
    var best_d: f32 = std.math.inf(f32);
    for (self.entities.items) |*o| {
        if (!self.salvageable(o, e.id)) continue;
        const d = @sqrt(sq(o.position[0] - e.position[0]) + sq(o.position[1] - e.position[1]) + sq(o.position[2] - e.position[2]));
        if (d < best_d) {
            best_d = d;
            best = o;
        }
    }
    const t = best orelse return;
    s.target = t.id;
    s.sent_home = false;
    self.steer(e, t.position);
}

pub fn sq(v: f32) f32 {
    return v * v;
}

/// The derelict reached the Ferengi's home: gone without an
/// explosion (DebriefingData::DestroyShip, salvaged).
pub fn salvaged(self: *World, t: *Entity) void {
    self.log.salvaged(t.id, self.tick);
    t.alive = false;
    t.recycled = true;
    t.speed = 0;
    self.clearGoal(t);
    t.attack = null;
    t.duty = .none;
}
