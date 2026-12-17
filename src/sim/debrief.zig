//! End-of-game statistics for the Admiral's Log, kept as the game's
//! DebriefingData does while a game runs.
//!
//! - Per team (0-9), DebriefingData::AddDataUsed (0x5f1710) adds to one
//!   of 21 values (`Stat`); the two maxima keep the largest count seen.
//! - Per team and ship class (CraftClass `shipClass`, stations 12), the
//!   crafts created and lost and the kills they made; the game derives
//!   these from its per-craft records (CraftData) when the log opens
//!   (TallyScreenInfo::FillInData), which comes to the same sums.
//!
//! Every craft created counts as built, those on the map at the start
//! too: DebriefingData is made before the map loads (GameOpenPreLoad)
//! and Craft::Init records each one (CreateShip); planets are not
//! crafts.

const std = @import("std");

pub const max_teams = 10;

/// eDebriefingData, from the callers of AddDataUsed and the Economy and
/// Military screens' use of GetDataUsed.
pub const Stat = enum(u8) {
    dilithium_gathered, // freighters unloading (TransferResources)
    dilithium_spent, // Producer::FinishBuild
    metal_gathered, // freighters and mining beams
    metal_spent,
    latinum_gathered,
    latinum_spent,
    biomatter_gathered, // "converted" on the Economy screen
    biomatter_spent,
    crew_enlisted, // Team::AddCrew
    crew_assigned, // crew of finished builds
    crew_killed, // Craft::KillCrew
    trade_profit, // CargoShip::UnloadCargo
    dilithium_bought, // TradingStation::BuyResource / SellResource
    dilithium_sold,
    metal_bought,
    metal_sold,
    research, // ResearchStation::CreatePod; science = 100 x this
    planets_colonized,
    planets_lost,
    max_planets, // largest count seen
    max_ships, // largest number of crafts seen
};
pub const stat_count = std.enums.values(Stat).len;

/// The Admiral's Log's class groups (stringToShipClass 0x702e08).
pub const class_names = [_][]const u8{ "assault", "battleship", "cruiser", "destroyer", "frigate", "scout", "cargo", "colony", "construction", "mining", "repair", "special", "station" };
pub const class_count = class_names.len;
pub const station_class = class_count - 1;

/// CraftClass's ship class: stations are 12, else the ODF's `shipClass`
/// (scout when missing or unknown).
pub fn classIndex(ship_class: []const u8, is_station: bool) u8 {
    if (is_station) return station_class;
    for (class_names, 0..) |n, i| if (std.ascii.eqlIgnoreCase(n, ship_class)) return @intCast(i);
    return 5;
}

pub const Tally = struct {
    built: u32 = 0,
    lost: u32 = 0,
    /// Enemy crafts this class destroyed ("Kills With").
    kills: u32 = 0,
    /// Enemy crafts of this class destroyed ("Destroyed"; the Military
    /// screen's "Killed").
    destroyed: u32 = 0,
};

/// How a craft record began (CraftData's creation type).
pub const Origin = union(enum) {
    /// Built or on the map at the start ("Commissioned").
    commissioned,
    /// Captured from `team` ("Taken from" / "Assimilated from").
    taken_from: i32,
};

/// How it ended.
pub const End = struct {
    tick: u64,
    kind: union(enum) {
        /// Destroyed by the craft of record `by`, if known.
        destroyed: ?u32,
        recycled,
        /// Towed off the map by a Ferengi scavenger ("Salvaged by
        /// Ferengi").
        salvaged,
        /// Captured by `team` ("Taken by" / "Assimilated by").
        taken: i32,
    },
};

/// One craft's service with one team (DebriefingData's CraftData): the
/// Ships and Build screens list these.
pub const Craft = struct {
    entity: u32,
    odf: []const u8,
    /// `unitName` ("Akira Class").
    unit_name: []const u8,
    /// The ship's own name ("USS Rapier"), or "".
    name: []const u8,
    team: i32,
    class: u8,
    /// Dilithium + metal + latinum + biomatter (GetCraftCost).
    cost: f32 = 0,
    /// A station (CraftClass+0x20d): the Tally's own ratings skip these.
    station: bool = false,
    /// `shipType` "N" (CraftClass+0x42c 'N'): never rated.
    noncombat: bool = false,
    tick: u64,
    origin: Origin = .commissioned,
    end: ?End = null,
    /// Taken out of the log by the mission script (RemoveFromAdLog): it
    /// no longer counts anywhere.
    removed: bool = false,
};

/// A kill: record `by` destroyed record `victim` (the Ships screen's
/// "Defeated" lines).
pub const Defeat = struct { tick: u64, by: u32, victim: u32 };

/// A battle (BattleData): fighting near one landmark (the nearest planet,
/// else the map) with no more than `battle_gap` between hits.
pub const Battle = struct {
    place: []const u8,
    /// The nth battle there (1st, 2nd, ...).
    number: u32,
    start: u64,
    /// The last hit so far.
    end: u64,
    /// Over (BattleData::SetEndDate, when a later hit there starts the
    /// next battle); a battle still running at the end shows no end date.
    closed: bool = false,
};

/// A craft (record) that took part in battle `battle`.
pub const BattleShip = struct { battle: u32, record: u32 };

/// A team's fleet (control group `group`, 1-9) that fought in `battle`
/// (BattleData::AddFleet): the Fleets Involved column.
pub const BattleFleet = struct { battle: u32, team: i32, group: u8 };

/// A craft (record) put in control group `group` (CraftData::EnterFleet,
/// from cOverViewImp::mBindGroup / AddCraftToGroup): "Entered Fleet n".
pub const FleetEntry = struct { tick: u64, record: u32, group: u8 };

/// A planet colonised (the Timeline's planet icons).
pub const Colony = struct { tick: u64, team: i32 };

/// Ticks without hits after which a landmark's battle is over, and after
/// which a craft joins a battle again (300 s; GameObject::registerTarget
/// Hit, BattleLandmark::AddShipToBattle).
pub const battle_gap: u64 = 3000;

/// DebriefingData::SaveCurrentStrength: every cfgTIMELINE_FREQ (2 s)
/// each team's strength, the cost of its crafts; at 1220 snapshots every
/// other one goes and the interval doubles.
pub const snapshot_ticks: u64 = 20;
pub const max_snapshots = 1220;
pub const Snapshot = struct { tick: u64, strength: [max_teams]u32 };

/// A BattleLandmark: a planet (by entity), or the map when there are no
/// planets. Two planets may share a name; each counts its own battles.
const Landmark = struct { id: u32, place: []const u8, battles: u32 = 0, active: ?u32 = null, last: u64 = 0 };

/// The landmark id when there is no planet.
pub const map_landmark = std.math.maxInt(u32);

pub const Log = struct {
    data: [max_teams][stat_count]f32 = @splat(@splat(0)),
    tally: [max_teams][class_count]Tally = @splat(@splat(.{})),
    /// Crafts alive per team, for `max_ships`.
    crafts: [max_teams]u32 = @splat(0),
    winner: [max_teams]bool = @splat(false),
    records: std.ArrayList(Craft) = .empty,
    defeats: std.ArrayList(Defeat) = .empty,
    /// Each entity's current record.
    current: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    battles: std.ArrayList(Battle) = .empty,
    battle_ships: std.ArrayList(BattleShip) = .empty,
    battle_fleets: std.ArrayList(BattleFleet) = .empty,
    fleets: std.ArrayList(FleetEntry) = .empty,
    /// Each entity's control group, if any.
    fleet_of: std.AutoHashMapUnmanaged(u32, u8) = .empty,
    landmarks: std.ArrayList(Landmark) = .empty,
    /// When each entity last joined a battle.
    joined: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    snapshots: std.ArrayList(Snapshot) = .empty,
    snapshot_interval: u64 = snapshot_ticks,
    colonies: std.ArrayList(Colony) = .empty,

    pub fn deinit(self: *Log, gpa: std.mem.Allocator) void {
        self.records.deinit(gpa);
        self.defeats.deinit(gpa);
        self.current.deinit(gpa);
        self.battles.deinit(gpa);
        self.battle_ships.deinit(gpa);
        self.battle_fleets.deinit(gpa);
        self.fleets.deinit(gpa);
        self.fleet_of.deinit(gpa);
        self.landmarks.deinit(gpa);
        self.joined.deinit(gpa);
        self.snapshots.deinit(gpa);
        self.colonies.deinit(gpa);
    }

    /// A copy whose lists live in `arena` (the strings stay shared).
    pub fn clone(self: *const Log, arena: std.mem.Allocator) !Log {
        var out: Log = .{ .data = self.data, .tally = self.tally, .crafts = self.crafts, .winner = self.winner, .snapshot_interval = self.snapshot_interval };
        try out.records.appendSlice(arena, self.records.items);
        try out.defeats.appendSlice(arena, self.defeats.items);
        try out.battles.appendSlice(arena, self.battles.items);
        try out.battle_ships.appendSlice(arena, self.battle_ships.items);
        try out.battle_fleets.appendSlice(arena, self.battle_fleets.items);
        try out.fleets.appendSlice(arena, self.fleets.items);
        try out.snapshots.appendSlice(arena, self.snapshots.items);
        try out.colonies.appendSlice(arena, self.colonies.items);
        return out;
    }

    /// Whether a craft hit at `tick` joins a battle (cheap check first).
    pub fn mayJoin(self: *const Log, target: u32, tick: u64) bool {
        const t = self.joined.get(target) orelse return true;
        return tick -| t > battle_gap;
    }

    /// A craft hit another (registerTargetHit): each joins the battle at
    /// landmark `landmark` (named `place`) unless it joined one less than
    /// `battle_gap` ago.
    pub fn hit(self: *Log, gpa: std.mem.Allocator, landmark: u32, place: []const u8, target: u32, shooter: u32, tick: u64) void {
        if (self.joined.get(target)) |t| if (tick -| t <= battle_gap) return;
        self.joined.put(gpa, target, tick) catch return;
        const l = for (self.landmarks.items) |*x| {
            if (x.id == landmark) break x;
        } else blk: {
            self.landmarks.append(gpa, .{ .id = landmark, .place = place }) catch return;
            break :blk &self.landmarks.items[self.landmarks.items.len - 1];
        };
        if (l.active) |a| if (tick -| l.last > battle_gap) {
            self.battles.items[a].closed = true;
            l.active = null;
        };
        const b = l.active orelse blk: {
            l.battles += 1;
            const index: u32 = @intCast(self.battles.items.len);
            self.battles.append(gpa, .{ .place = place, .number = l.battles, .start = tick, .end = tick }) catch return;
            l.active = index;
            break :blk index;
        };
        l.last = tick;
        self.battles.items[b].end = tick;
        for ([_]u32{ target, shooter }) |entity| {
            const r = self.current.get(entity) orelse continue;
            for (self.battle_ships.items) |s| {
                if (s.battle == b and s.record == r) break;
            } else self.battle_ships.append(gpa, .{ .battle = b, .record = r }) catch {};
            const group = self.fleet_of.get(entity) orelse continue;
            const team = self.records.items[r].team;
            for (self.battle_fleets.items) |f| {
                if (f.battle == b and f.team == team and f.group == group) break;
            } else self.battle_fleets.append(gpa, .{ .battle = b, .team = team, .group = group }) catch {};
        }
    }

    /// Entity `entity` left its control group (Ctrl+Minus).
    pub fn leftFleet(self: *Log, entity: u32) void {
        _ = self.fleet_of.remove(entity);
    }

    /// Entity `entity` was put in control group `group` (0-9).
    pub fn enteredFleet(self: *Log, gpa: std.mem.Allocator, entity: u32, group: u8, tick: u64) void {
        const r = self.current.get(entity) orelse return;
        if (self.fleet_of.get(entity)) |g| if (g == group) return;
        self.fleet_of.put(gpa, entity, group) catch return;
        self.fleets.append(gpa, .{ .tick = tick, .record = r, .group = group }) catch {};
    }

    /// Records each team's strength if a snapshot is due at `tick`.
    pub fn snapshot(self: *Log, gpa: std.mem.Allocator, tick: u64, strength: [max_teams]u32) void {
        if (tick % self.snapshot_interval != 0) return;
        if (self.snapshots.items.len >= max_snapshots) {
            // ReduceTimelineSnaps: keep every other one.
            var j: usize = 0;
            var i: usize = 0;
            while (i < self.snapshots.items.len) : (i += 2) {
                self.snapshots.items[j] = self.snapshots.items[i];
                j += 1;
            }
            self.snapshots.shrinkRetainingCapacity(j);
            self.snapshot_interval *= 2;
            if (tick % self.snapshot_interval != 0) return;
        }
        self.snapshots.append(gpa, .{ .tick = tick, .strength = strength }) catch {};
    }

    pub fn colonised(self: *Log, gpa: std.mem.Allocator, team: i32, tick: u64) void {
        self.colonies.append(gpa, .{ .tick = tick, .team = team }) catch {};
    }

    fn teamIndex(team: i32) ?usize {
        return if (team >= 0 and team < max_teams) @intCast(team) else null;
    }

    /// AddDataUsed: adds `v`; for the maxima, keeps the larger.
    pub fn add(self: *Log, stat: Stat, team: i32, v: f32) void {
        const t = teamIndex(team) orelse return;
        const slot = &self.data[t][@backingInt(stat)];
        switch (stat) {
            .max_planets, .max_ships => slot.* = @max(slot.*, v),
            else => slot.* += v,
        }
    }

    pub fn get(self: *const Log, stat: Stat, team: i32) f32 {
        const t = teamIndex(team) orelse return 0;
        return self.data[t][@backingInt(stat)];
    }

    /// A craft joined `c.team` (built, placed, or captured): CreateShip.
    pub fn created(self: *Log, gpa: std.mem.Allocator, c: Craft) void {
        const t = teamIndex(c.team) orelse return;
        self.tally[t][c.class].built += 1;
        self.crafts[t] += 1;
        self.add(.max_ships, c.team, @floatFromInt(self.crafts[t]));
        const index: u32 = @intCast(self.records.items.len);
        self.records.append(gpa, c) catch return;
        self.current.put(gpa, c.entity, index) catch {};
    }

    /// Ends entity's current record; its index.
    fn close(self: *Log, entity: u32, end: End) ?u32 {
        const i = self.current.get(entity) orelse return null;
        const r = &self.records.items[i];
        if (r.end == null) r.end = end;
        _ = self.current.remove(entity);
        return i;
    }

    /// Entity `entity` was destroyed, by entity `killer` if known.
    pub fn lost(self: *Log, gpa: std.mem.Allocator, entity: u32, tick: u64, killer: ?u32) void {
        const ki: ?u32 = if (killer) |k| self.current.get(k) else null;
        const victim = self.close(entity, .{ .tick = tick, .kind = .{ .destroyed = ki } }) orelse return;
        const r = self.records.items[victim];
        if (teamIndex(r.team)) |t| {
            self.tally[t][r.class].lost += 1;
            self.crafts[t] -|= 1;
        }
        const k = ki orelse return;
        const kr = self.records.items[k];
        if (teamIndex(kr.team)) |kt| {
            self.tally[kt][kr.class].kills += 1;
            self.tally[kt][r.class].destroyed += 1;
        }
        self.defeats.append(gpa, .{ .tick = tick, .by = k, .victim = victim }) catch {};
    }

    /// Entity `entity` was captured by `team`: its record ends, a new
    /// one begins (ChangeShipTeam). Counts as lost for the old team.
    pub fn captured(self: *Log, gpa: std.mem.Allocator, entity: u32, tick: u64, team: i32) void {
        const i = self.close(entity, .{ .tick = tick, .kind = .{ .taken = team } }) orelse return;
        const r = self.records.items[i];
        if (teamIndex(r.team)) |t| {
            self.tally[t][r.class].lost += 1;
            self.crafts[t] -|= 1;
        }
        var n = r;
        n.team = team;
        n.tick = tick;
        n.origin = .{ .taken_from = r.team };
        n.end = null;
        self.created(gpa, n);
    }

    /// Entity `entity` was towed away by the Ferengi: lost, nobody's kill.
    pub fn salvaged(self: *Log, entity: u32, tick: u64) void {
        const i = self.close(entity, .{ .tick = tick, .kind = .salvaged }) orelse return;
        const r = self.records.items[i];
        if (teamIndex(r.team)) |t| {
            self.tally[t][r.class].lost += 1;
            self.crafts[t] -|= 1;
        }
    }

    /// Entity `entity` left its team without being lost (recycled).
    pub fn left(self: *Log, entity: u32, tick: u64) void {
        const i = self.close(entity, .{ .tick = tick, .kind = .recycled }) orelse return;
        if (teamIndex(self.records.items[i].team)) |t| self.crafts[t] -|= 1;
    }

    /// A colony ship that went down into its planet: no longer one of the
    /// team's crafts, but neither lost nor recycled (its history ends at
    /// Commissioned, and the Build tab does not count it lost).
    pub fn landed(self: *Log, entity: u32) void {
        const i = self.current.get(entity) orelse return;
        _ = self.current.remove(entity);
        if (teamIndex(self.records.items[i].team)) |t| self.crafts[t] -|= 1;
    }

    /// The script took `entity` out of the Admiral's Log
    /// (DebriefingData::RemoveShipFromAdLog 0x5f1a20 deletes every
    /// record of that handle): its builds, losses and kills no longer
    /// count.
    pub fn remove(self: *Log, entity: u32) void {
        for (self.records.items, 0..) |*r, i| {
            if (r.entity != entity or r.removed) continue;
            r.removed = true;
            const t = teamIndex(r.team) orelse continue;
            self.tally[t][r.class].built -|= 1;
            if (r.end) |e| switch (e.kind) {
                .destroyed, .salvaged, .taken => self.tally[t][r.class].lost -|= 1,
                .recycled => {},
            } else {
                _ = self.current.remove(entity);
                self.crafts[t] -|= 1;
            }
            for (self.defeats.items) |d| if (d.by == i) {
                const v = self.records.items[d.victim];
                self.tally[t][r.class].kills -|= 1;
                self.tally[t][v.class].destroyed -|= 1;
            };
        }
    }

    /// Whether `entity` has a current record.
    pub fn isRecorded(self: *const Log, entity: u32) bool {
        return self.current.contains(entity);
    }

    /// Totals over the ship classes (`stations` false) or the stations.
    pub fn sum(self: *const Log, team: i32, stations: bool) Tally {
        var out: Tally = .{};
        const t = teamIndex(team) orelse return out;
        for (self.tally[t], 0..) |c, i| {
            if ((i == station_class) != stations) continue;
            out.built += c.built;
            out.lost += c.lost;
            out.kills += c.kills;
            out.destroyed += c.destroyed;
        }
        return out;
    }
};

test "battles and snapshots" {
    const gpa = std.testing.allocator;
    var log: Log = .{};
    defer log.deinit(gpa);
    const base: Craft = .{ .entity = 1, .odf = "x", .unit_name = "X", .name = "", .team = 1, .class = 0, .tick = 0 };
    log.created(gpa, base);
    var e = base;
    e.entity = 2;
    e.team = 2;
    log.created(gpa, e);
    log.enteredFleet(gpa, 1, 2, 50);
    log.hit(gpa, 7, "Vega", 1, 2, 100);
    log.hit(gpa, 7, "Vega", 2, 1, 150);
    try std.testing.expectEqual(@as(usize, 1), log.battles.items.len);
    try std.testing.expectEqual(@as(usize, 2), log.battle_ships.items.len);
    try std.testing.expectEqual(@as(usize, 1), log.battle_fleets.items.len);
    try std.testing.expectEqual(@as(u8, 2), log.battle_fleets.items[0].group);
    // Long after: a second battle there; the first is over.
    log.hit(gpa, 7, "Vega", 1, 2, 100 + battle_gap + 500);
    try std.testing.expectEqual(@as(usize, 2), log.battles.items.len);
    try std.testing.expectEqual(@as(u32, 2), log.battles.items[1].number);
    try std.testing.expect(log.battles.items[0].closed);
    try std.testing.expect(!log.battles.items[1].closed);
    // Another planet of the same name keeps its own count.
    log.hit(gpa, 8, "Vega", 2, 1, 100 + 2 * battle_gap + 1000);
    try std.testing.expectEqual(@as(u32, 1), log.battles.items[2].number);
    var t: u64 = 0;
    while (t < snapshot_ticks * (max_snapshots + 10)) : (t += snapshot_ticks) log.snapshot(gpa, t, @splat(1));
    try std.testing.expect(log.snapshots.items.len <= max_snapshots);
    try std.testing.expectEqual(snapshot_ticks * 2, log.snapshot_interval);
}

test "stats, maxima and records" {
    const gpa = std.testing.allocator;
    var log: Log = .{};
    defer log.deinit(gpa);
    log.add(.dilithium_gathered, 1, 100);
    log.add(.dilithium_gathered, 1, 50);
    try std.testing.expectEqual(@as(f32, 150), log.get(.dilithium_gathered, 1));
    log.add(.max_planets, 2, 3);
    log.add(.max_planets, 2, 1);
    try std.testing.expectEqual(@as(f32, 3), log.get(.max_planets, 2));
    log.add(.metal_spent, 12, 1); // out of range: ignored
    const destroyer = classIndex("Destroyer", false);
    const cruiser = classIndex("cruiser", false);
    const base: Craft = .{ .entity = 0, .odf = "x", .unit_name = "X", .name = "", .team = 1, .class = destroyer, .tick = 0 };
    var a = base;
    a.entity = 1;
    log.created(gpa, a);
    a.entity = 2;
    log.created(gpa, a);
    var s = base;
    s.entity = 3;
    s.class = classIndex("", true);
    log.created(gpa, s);
    var e = base;
    e.entity = 4;
    e.team = 2;
    e.class = cruiser;
    log.created(gpa, e);
    try std.testing.expectEqual(@as(f32, 3), log.get(.max_ships, 1));
    log.lost(gpa, 1, 50, 4);
    try std.testing.expectEqual(@as(u32, 1), log.sum(2, false).kills);
    try std.testing.expectEqual(@as(u32, 1), log.tally[2][destroyer].destroyed);
    try std.testing.expectEqual(@as(u32, 1), log.defeats.items.len);
    try std.testing.expectEqual(@as(u32, 0), log.defeats.items[0].victim);
    try std.testing.expectEqual(@as(u32, 3), log.defeats.items[0].by);
    const ships = log.sum(1, false);
    try std.testing.expectEqual(@as(u32, 2), ships.built);
    try std.testing.expectEqual(@as(u32, 1), ships.lost);
    try std.testing.expectEqual(@as(u32, 1), log.sum(1, true).built);
    log.captured(gpa, 2, 60, 2);
    try std.testing.expectEqual(@as(usize, 5), log.records.items.len);
    try std.testing.expectEqual(Origin{ .taken_from = 1 }, log.records.items[4].origin);
    try std.testing.expectEqual(@as(u8, 5), classIndex("whatever", false));
}

test "a ship taken out of the log no longer counts" {
    const gpa = std.testing.allocator;
    var log: Log = .{};
    defer log.deinit(gpa);
    const destroyer = classIndex("Destroyer", false);
    const base: Craft = .{ .entity = 0, .odf = "x", .unit_name = "X", .name = "", .team = 1, .class = destroyer, .tick = 0 };
    var a = base;
    a.entity = 1;
    log.created(gpa, a);
    var b = base;
    b.entity = 2;
    b.team = 2;
    log.created(gpa, b);
    // Ship 1 kills ship 2, then the script removes ship 1.
    log.lost(gpa, 2, 10, 1);
    try std.testing.expectEqual(@as(u32, 1), log.sum(1, false).kills);
    log.remove(1);
    try std.testing.expectEqual(@as(u32, 0), log.sum(1, false).built);
    try std.testing.expectEqual(@as(u32, 0), log.sum(1, false).kills);
    try std.testing.expect(!log.isRecorded(1));
    // The loss of ship 2 still counts for its own team.
    try std.testing.expectEqual(@as(u32, 1), log.sum(2, false).lost);
    // Removing again changes nothing.
    log.remove(1);
    try std.testing.expectEqual(@as(u32, 0), log.sum(1, false).built);
}
