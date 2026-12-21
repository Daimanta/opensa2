//! Trading stations, buying and selling, recycling resources. World's
//! methods for this live here; World (world.zig) names each, so they are
//! called as world.method() as before.

const std = @import("std");
const world = @import("world.zig");
const World = world.World;
const economy = @import("economy.zig");
const Entity = world.Entity;
const Resources = world.Resources;
const TradeCargo = world.TradeCargo;
const dt = world.dt;
const Exchange = World.Exchange;
const ExchangeResult = World.ExchangeResult;
const exchange_amount = World.exchange_amount;
const exchange_rate = World.exchange_rate;
const distance = World.distance;
const nearest = World.nearest;
const radiusOf = World.radiusOf;
const shipRadius = World.shipRadius;
const startSpline = World.startSpline;
const followSpline = World.followSpline;
const repairLineDir = World.repairLineDir;
const leaveDock = World.leaveDock;

pub fn isTradingStation(e: *const Entity) bool {
    return e.alive and e.complete() and if (e.object_type) |t| t.kind == .trading_station else false;
}

/// The nearest complete trading station of `team`, other than `except`.
pub fn nearestTradingStation(self: *World, at: [3]f32, team: i32, except: u32) ?*Entity {
    var best: ?*Entity = null;
    var best_d: f32 = std.math.inf(f32);
    for (self.entities.items) |*o| {
        if (o.id == except or o.team != team or !isTradingStation(o)) continue;
        const d = distance(o.position, at);
        if (d < best_d) {
            best_d = d;
            best = o;
        }
    }
    return best;
}

/// What a cargo ship loads next (the trade menu).
pub fn setTradeCargo(self: *World, id: u32, cargo: TradeCargo) void {
    const e = self.get(id) orelse return;
    e.trade_next = cargo;
}

/// Trade with `goal` (a trading station): the ship loads at its team's
/// nearest other trading station, delivers to the goal and goes round
/// again (CargoShipProcess: start = the nearest own station, goal =
/// the one ordered).
pub fn orderTrade(self: *World, id: u32, goal_id: u32) void {
    if (self.orderLocked(id)) return;
    const e = self.get(id) orelse return;
    const goal = self.get(goal_id) orelse return;
    const t = e.object_type orelse return;
    if (!e.alive or !t.cargo_ship or !isTradingStation(goal) or !self.mayTradeAt(e, goal)) return;
    self.order(id, e.position);
    self.clearGoal(e);
    const start = self.nearestTradingStation(e.position, e.team, goal_id);
    e.trade_goal = goal_id;
    e.trade_start = if (start) |s| s.id else 0;
    e.trade_leg = if (e.trade_amount > 0) .to_goal else if (start != null) .to_start else .off;
}

pub fn raceTrades(self: *const World, team: i32) bool {
    if (team < 0 or team >= economy.max_teams) return true;
    return self.race_crew[@intCast(team)].can_trade;
}

/// CargoShipProcess::Handle_New_Command's START_TRADE / END_TRADE
/// checks: a finished trading station, and both the ship's and the
/// station's race may trade.
pub fn mayTradeAt(self: *const World, e: *const Entity, st: *const Entity) bool {
    return st.alive and st.complete() and self.raceTrades(e.team) and self.raceTrades(st.team);
}

/// START_TRADE (AiCommand 0x22, strade.odf): `station_id` becomes the
/// cargo ship's start station; with a goal station too it starts
/// trading (SetStartStation, then command TRADE 0x24).
pub fn orderTradeStart(self: *World, id: u32, station_id: u32) void {
    if (self.orderLocked(id)) return;
    const e = self.get(id) orelse return;
    const st = self.get(station_id) orelse return;
    const t = e.object_type orelse return;
    if (!e.alive or !t.cargo_ship or !isTradingStation(st) or !self.mayTradeAt(e, st)) return;
    e.trade_start = station_id;
    if (e.trade_goal == 0 or e.trade_goal == station_id or self.getConst(e.trade_goal) == null) return;
    self.order(id, e.position);
    self.clearGoal(e);
    e.trade_leg = if (e.trade_amount > 0) .to_goal else .to_start;
}

/// END_TRADE (AiCommand 0x23, etrade.odf): `station_id` becomes the
/// goal station. A ship carrying resources delivers them there
/// (GIVE_RESOURCE 0x25); otherwise, with a start station, it trades.
pub fn orderTradeEnd(self: *World, id: u32, station_id: u32) void {
    if (self.orderLocked(id)) return;
    const e = self.get(id) orelse return;
    const st = self.get(station_id) orelse return;
    const t = e.object_type orelse return;
    if (!e.alive or !t.cargo_ship or !isTradingStation(st) or !self.mayTradeAt(e, st)) return;
    e.trade_goal = station_id;
    const has_start = e.trade_start != 0 and e.trade_start != station_id and self.getConst(e.trade_start) != null;
    if (e.trade_amount <= 0 and !has_start) return;
    self.order(id, e.position);
    self.clearGoal(e);
    e.trade_leg = if (e.trade_amount > 0) .to_goal else .to_start;
}

/// TradingStation::BuyResource (0x4be3d0, BUY_RESOURCE 0x28): 100 of
/// the resource for 100 / 0.7 latinum, if the station's race may
/// trade.
pub fn buyResource(self: *World, station_id: u32, what: Exchange) ExchangeResult {
    const st = self.get(station_id) orelse return .refused;
    if (!st.alive or !st.complete() or !isTradingStation(st) or !self.raceTrades(st.team)) return .refused;
    const r = self.teamResources(st.team) orelse return .refused;
    const cost = exchange_amount / exchange_rate;
    if (r.latinum < cost) return .short_latinum;
    r.latinum -= cost;
    switch (what) {
        .dilithium => r.dilithium += exchange_amount,
        .metal => r.metal += exchange_amount,
    }
    return .done;
}

/// TradingStation::SellResource (0x4be530, SELL_RESOURCE 0x29): 100 of
/// the resource for 70 latinum.
pub fn sellResource(self: *World, station_id: u32, what: Exchange) ExchangeResult {
    const st = self.get(station_id) orelse return .refused;
    if (!st.alive or !st.complete() or !isTradingStation(st)) return .refused;
    const r = self.teamResources(st.team) orelse return .refused;
    const have = switch (what) {
        .dilithium => &r.dilithium,
        .metal => &r.metal,
    };
    if (have.* < exchange_amount) return if (what == .dilithium) .short_dilithium else .short_metal;
    have.* -= exchange_amount;
    r.latinum += exchange_amount * exchange_rate;
    return .done;
}

/// ControlButton::GetExchangeRate (0x4e6bd0), the number on a trading
/// station's buy and sell buttons: floor(100 / rate + 0.5) latinum to buy
/// 100, floor(100 x rate + 0.5) for selling 100. Economy::
/// GetDilithiumExchangeRate and GetMetalExchangeRate are both 0.7 for
/// every team: 143 and 70.
pub fn exchangeButtonNumber(buy: bool) i32 {
    return @intFromFloat(@floor((if (buy) 1 / exchange_rate else exchange_rate) * 100 + 0.5));
}

/// The number on a recycler's buttons (ControlButton::Render 0x4e64e0,
/// RECYCLE_METAL and RECYCLE_DILITHIUM): floor(100 / its
/// recycleExchangeRate + 0.5), what 100 of the other resource costs.
pub fn recycleButtonNumber(rate: f32) i32 {
    return @intFromFloat(@floor(100 / rate + 0.5));
}

test "exchange buttons: 143 latinum to buy 100, 70 for selling 100, 200 to recycle at 0.5" {
    try std.testing.expectEqual(@as(i32, 143), exchangeButtonNumber(true));
    try std.testing.expectEqual(@as(i32, 70), exchangeButtonNumber(false));
    try std.testing.expectEqual(@as(i32, 200), recycleButtonNumber(0.5));
}

/// Shipyard::RecycleResource (0x4bbed0; RECYCLE_METAL 0x37 gives
/// dilithium, RECYCLE_DILITHIUM 0x38 metal): 100 of `to` for 100 /
/// recycleExchangeRate of the other.
pub fn recycleResource(self: *World, id: u32, to: Exchange) ExchangeResult {
    const e = self.get(id) orelse return .refused;
    const t = e.object_type orelse return .refused;
    if (!e.alive or !e.complete() or !t.recycler or t.recycle_exchange_rate <= 0) return .refused;
    const r = self.teamResources(e.team) orelse return .refused;
    const cost = exchange_amount / t.recycle_exchange_rate;
    switch (to) {
        .dilithium => {
            if (r.metal < cost) return .short_metal;
            r.metal -= cost;
            r.dilithium += exchange_amount;
        },
        .metal => {
            if (r.dilithium < cost) return .short_dilithium;
            r.dilithium -= cost;
            r.metal += exchange_amount;
        },
    }
    return .done;
}

/// Craft::NeedResourceExchange (0x4cab20): `plenty` over 1200 while
/// `short` is under 100 or a fifth of it.
pub fn needResourceExchange(plenty: f32, short: f32) bool {
    if (plenty <= 1200) return false;
    return short < 100 or plenty / short > 5;
}

/// Shipyard::AIRecycleResources (0x4bbf80), from Shipyard::Simulate
/// every frame: a computer player's recycler (not special forces)
/// turns metal into 100 dilithium when metal is plentiful and
/// dilithium short, else dilithium into 100 metal the other way
/// round, at the station's exchange rate. Short of the price it says
/// InsufficientMetal/DilithiumToBuy to its own team (unheard; not
/// queued here).
pub fn aiRecycleResources(self: *World) void {
    for (self.entities.items) |*e| {
        if (!e.alive or e.special_forces or e.team < 0 or e.team >= economy.max_teams) continue;
        if (self.ai[@intCast(e.team)] == null) continue;
        const t = e.object_type orelse continue;
        if (!t.recycler) continue;
        const r = self.teamResources(e.team) orelse continue;
        if (needResourceExchange(r.metal, r.dilithium)) {
            _ = self.recycleResource(e.id, .dilithium);
        } else if (needResourceExchange(r.dilithium, r.metal)) {
            _ = self.recycleResource(e.id, .metal);
        }
    }
}

/// Trade goods' profit in latinum (CargoShip::mGetCargoProfit): the
/// distance d from where they were loaded, rounded to tens; a tenth
/// under 1300 units, a fifth under 3200; a tenth again between
/// stations of one team.
pub fn cargoProfit(from: *const Entity, to: *const Entity) f32 {
    const d = distance(from.position, to.position);
    var p = @floor(d * 0.1 + 0.5);
    if (d < 1300) {
        p *= 0.1;
    } else if (d < 3200) p *= 0.2;
    if (from.team == to.team) p *= 0.1;
    return p;
}

pub fn tradeStock(self: *World, team: i32, cargo: TradeCargo) ?*f32 {
    const r = self.teamResources(team) orelse return null;
    return switch (cargo) {
        .dilithium => &r.dilithium,
        .latinum => &r.latinum,
        .metal => &r.metal,
        .crew => &r.crew,
        .goods => null,
    };
}

pub fn updateTrade(self: *World, e: *Entity) void {
    if (e.trade_leg == .off) return;
    const t = e.object_type orelse return;
    const start = self.get(e.trade_start);
    const goal = self.get(e.trade_goal) orelse {
        e.trade_leg = .off;
        return;
    };
    if (!isTradingStation(goal)) {
        e.trade_leg = .off;
        return;
    }
    switch (e.trade_leg) {
        .off => {},
        .to_start, .to_goal => {
            const there = if (e.trade_leg == .to_start) (start orelse {
                e.trade_leg = .off;
                return;
            }) else goal;
            // CargoShipProcess::Trade (0x42c6d0) gives the ship the same
            // docking command a freighter gets: into the station's
            // MiningQueueManager, along its line and into the dock.
            if (e.dock != there.id) {
                e.dock = there.id;
                e.dock_stage = 0;
            }
            const d = self.unloadDock(there);
            switch (e.dock_stage) {
                0 => {
                    const spot = self.repairQueueSpot(there, d, e);
                    const near = @max(4 * shipRadius(e), 150);
                    if (distance(e.position, spot) > near) {
                        if (e.goal == null or distance(e.goal.?, spot) > 30) {
                            self.setGoal(e, spot);
                            e.self_goal = true;
                        }
                        return;
                    }
                    self.clearGoal(e);
                    e.repair_since = self.tick;
                    e.dock_stage = 1;
                    startSpline(e, spot, repairLineDir(there, d));
                },
                1 => {
                    if (followSpline(e)) e.dock_stage = 2;
                },
                else => if (self.slideInLine(there, d, e)) {
                    e.trade_leg = if (e.trade_leg == .to_start) .loading else .unloading;
                    self.playAnim(there, .loop);
                },
            }
        },
        .loading => {
            const s = start orelse {
                e.trade_leg = .off;
                return;
            };
            if (!isTradingStation(s)) {
                e.trade_leg = .off;
                return;
            }
            if (e.trade_amount == 0) {
                e.trade_loaded = e.trade_next;
                // Which of the station's goods (an assumption: the
                // original's pick in LoadCargo is not worked out).
                if (e.trade_loaded == .goods) if (s.object_type) |st| if (st.trade_goods.len > 0) {
                    e.goods_station = s.id;
                    e.goods_kind = @intCast((e.id +% @as(u32, @truncate(self.tick))) % st.trade_goods.len);
                };
            }
            const rate = (if (s.object_type) |st| st.cargo_transfer_rate else 50) * dt;
            var n = @min(rate, t.trade_capacity - e.trade_amount);
            if (self.tradeStock(e.team, e.trade_loaded)) |stock| {
                n = @min(n, stock.*);
                stock.* -= n;
            } else e.trade_from = s.id;
            e.trade_amount += n;
            // Full, or the stock has run dry with something aboard: out
            // of the dock and on to the goal.
            if (e.trade_amount >= t.trade_capacity or (n <= 0 and e.trade_amount > 0)) {
                e.trade_leg = .to_goal;
                undock(self, s, e);
            }
        },
        .unloading => {
            const rate = (if (goal.object_type) |gt| gt.cargo_transfer_rate else 50) * dt;
            const n = @min(rate, e.trade_amount);
            e.trade_amount -= n;
            if (e.trade_loaded != .goods) {
                // Resources go to the station's team and count as
                // traded to it (Team::Register*Trade).
                if (self.tradeStock(goal.team, e.trade_loaded)) |stock| stock.* += n;
                if (e.team >= 0 and e.team < economy.max_teams and goal.team >= 0 and goal.team < economy.max_teams)
                    self.traded[@intCast(e.team)][@intCast(goal.team)][@backingInt(e.trade_loaded)] += n;
            } else if (e.trade_amount <= 0) {
                // Goods pay when the hold is empty: the station's team
                // keeps its share, the ship's team gets the rest.
                if (self.get(e.trade_from)) |from| {
                    const profit = cargoProfit(from, goal);
                    const share = profit * (if (goal.object_type) |gt| gt.trade_profit_percent else 15) * 0.01;
                    if (self.teamResources(goal.team)) |r| r.latinum += share;
                    if (self.teamResources(e.team)) |r| r.latinum += profit - share;
                    self.log.add(.trade_profit, e.team, profit - share);
                }
            }
            if (e.trade_amount <= 0) {
                e.trade_amount = 0;
                e.trade_leg = if (start != null) .to_start else .off;
                undock(self, goal, e);
            }
        },
    }
}

/// Out of a station's dock through its output queue, as a freighter
/// leaves (the station's docking animation stops).
fn undock(self: *World, st: *Entity, e: *Entity) void {
    leaveDock(st, self.unloadDock(st), e);
    e.dock = null;
    st.anim = .{};
}
