//! Teams: resources, officers, costs, giving resources and units, diplomacy
//! and cease-fires. World's methods for this live here; World (world.zig)
//! names each, so they are called as world.method() as before.

const std = @import("std");
const world = @import("world.zig");
const World = world.World;
const bzn = @import("../formats/bzn.zig");
const types = @import("types.zig");
const economy = @import("economy.zig");
const Entity = world.Entity;
const GiveKind = world.GiveKind;
const ObjectType = world.ObjectType;
const Resources = world.Resources;
const dt = world.dt;
const isMothershipType = world.isMothershipType;
const race_8472 = world.race_8472;
const race_borg = world.race_borg;

pub fn setStartingResources(self: *World, r: Resources) void {
    for (self.teams[1..]) |*t| t.* = r;
    @memset(self.officer_base[1..], r.officers);
    self.updateOfficers();
}

/// Officers work as a cap: every unit uses its `officerCost` while it
/// exists (map units included), and so do queued builds and stations
/// a construction ship is on its way to place. The limit is the
/// team's starting limit plus `officerGain` of its finished stations.
/// `teams[t].officers` (what building checks) is what is left.
pub fn updateOfficers(self: *World) void {
    const n = economy.max_teams;
    var used: [n]f32 = @splat(0);
    var limit = self.officer_base;
    for (self.entities.items) |*e| {
        if (!e.alive or e.team <= 0 or e.team >= n) continue;
        const ti: usize = @intCast(e.team);
        if (e.object_type) |t| {
            used[ti] += t.costs.officers;
            if (e.complete()) limit[ti] += t.officer_gain;
        }
        // Only builds under way hold officers (paid at StartBuild).
        if (e.build_paid) if (e.queue[0]) |qt| {
            used[ti] += qt.costs.officers;
        };
        if (e.job) |j| if (j.station == null and j.paid) {
            used[ti] += j.object_type.costs.officers;
        };
    }
    for (1..n) |t| {
        self.officers_used[t] = used[t];
        self.officer_limit[t] = limit[t];
        self.teams[t].officers = @max(limit[t] - used[t], 0);
    }
}

pub fn teamResources(self: *World, team: i32) ?*Resources {
    if (team <= 0 or team >= economy.max_teams) return null;
    return &self.teams[@intCast(team)];
}

/// CommDisplay::CanPlayerGiveToPlayer (0x515130): two different
/// teams in the game where neither has the other as an enemy (allied
/// or neutral will do). The original also wants both to be human
/// players; we let computer players take part (see docs/re/shell.md).
pub fn mayGive(self: *const World, from: i32, to: i32) bool {
    if (from == to or from <= 0 or to <= 0 or from >= economy.max_teams or to >= economy.max_teams) return false;
    const a: usize = @intCast(from);
    const b: usize = @intCast(to);
    if (!self.active[a] or !self.active[b]) return false;
    const enemy_ab = !self.allied[a][b] and !self.neutral[a][b];
    const enemy_ba = !self.allied[b][a] and !self.neutral[b][a];
    return !enemy_ab and !enemy_ba;
}

/// Whether a race can hold a resource (TransferX vtable +0x14): only
/// Species 8472 holds biomatter, and it holds nothing else; the Borg
/// hold no latinum.
pub fn raceUses(race: u8, kind: GiveKind) bool {
    return switch (kind) {
        .biomatter => race == race_8472,
        .latinum => race != race_8472 and race != race_borg,
        else => race != race_8472,
    };
}

/// CommDisplay::ProcessGiveResource (0x510af0): `from` hands `to` up
/// to `amount` of a resource, never more than it has. Biomatter for
/// a race without it arrives as a quarter as much metal and a quarter
/// as much dilithium; crew or metal for Species 8472 as half as much
/// biomatter. A resource the giver or taker cannot hold otherwise is
/// not given. Returns the amount taken from `from`.
pub fn giveResource(self: *World, from: i32, to: i32, kind: GiveKind, amount: f32) f32 {
    if (!self.instant_trade or !self.mayGive(from, to)) return 0;
    const giver = self.teamResources(from).?;
    const taker = self.teamResources(to).?;
    const have = switch (kind) {
        .dilithium => giver.dilithium,
        .metal => giver.metal,
        .latinum => giver.latinum,
        .crew => giver.crew,
        .biomatter => giver.biomatter,
    };
    const given = @min(have, amount);
    if (given <= 0) return 0;
    const giver_race = self.team_race[@intCast(from)];
    const taker_race = self.team_race[@intCast(to)];
    if (kind == .biomatter and !raceUses(taker_race, .biomatter)) {
        giver.biomatter -= given;
        taker.metal += given * 0.25;
        taker.dilithium += given * 0.25;
        return given;
    }
    if ((kind == .crew or kind == .metal) and !raceUses(taker_race, kind) and raceUses(taker_race, .biomatter)) {
        if (kind == .crew) giver.crew -= given else giver.metal -= given;
        taker.biomatter += given * 0.5;
        return given;
    }
    if (!raceUses(giver_race, kind) or !raceUses(taker_race, kind)) return 0;
    switch (kind) {
        .dilithium => {
            giver.dilithium -= given;
            taker.dilithium += given;
        },
        .metal => {
            giver.metal -= given;
            taker.metal += given;
        },
        .latinum => {
            giver.latinum -= given;
            taker.latinum += given;
        },
        .crew => {
            giver.crew -= given;
            taker.crew += given;
        },
        .biomatter => {
            giver.biomatter -= given;
            taker.biomatter += given;
        },
    }
    return given;
}

/// CommDisplay::ActionReceived for Give Units (0x511be0): `from`'s
/// crafts among `ids` go to `to` (GameObject::SetTeam), but not
/// starbases (`is_starbase`) or anything that builds (a Producer:
/// yards, construction ships, mining stations). They drop what they
/// were doing. Returns how many changed hands.
pub fn giveUnits(self: *World, from: i32, to: i32, ids: []const u32) usize {
    if (!self.allow_give or !self.mayGive(from, to)) return 0;
    var n: usize = 0;
    for (ids) |id| {
        const e = self.get(id) orelse continue;
        if (!e.alive or e.team != from) continue;
        const t = e.object_type orelse continue;
        if (t.kind == .starbase or t.build_items.len > 0) continue;
        e.team = to;
        World.classShields(e);
        e.attack = null;
        e.attack_ordered = false;
        e.duty = .none;
        e.special_forces = false;
        e.ai_rolled = false;
        self.leaveGroup(e);
        self.clearGoal(e);
        e.post = null;
        n += 1;
    }
    if (n > 0) self.updateOfficers();
    return n;
}

pub fn costOfPub(t: *const ObjectType) Resources {
    return costOf(t);
}

/// What `t` costs `team`, with its AI handicap.
pub fn teamCost(self: *const World, team: i32, t: *const ObjectType) Resources {
    var c = costOf(t);
    var f = self.unit_cost_scale;
    if (team >= 0 and team < economy.max_teams) f *= self.cost_factor[@intCast(team)];
    if (f != 1) {
        // Get_*_Cost: trunc(cost x unit cost x AI handicap).
        c.dilithium = @trunc(c.dilithium * f);
        c.metal = @trunc(c.metal * f);
        c.latinum = @trunc(c.latinum * f);
        c.biomatter = @trunc(c.biomatter * f);
    }
    return c;
}

/// Seconds per second of building for `team` (its AI build handicap).
pub fn buildRate(self: *const World, team: i32, t: *const ObjectType) f32 {
    var f = if (team >= 0 and team < economy.max_teams) self.build_factor[@intCast(team)] else 1;
    if ((t.kind == .ship or t.evolver) and !isMothershipType(t)) f *= self.ship_build_scale;
    return self.dev.speed() / @max(f, 0.05);
}

pub fn costOf(t: *const ObjectType) Resources {
    const c = t.costs;
    return .{ .dilithium = c.dilithium, .metal = c.metal, .latinum = c.latinum, .biomatter = c.biomatter, .crew = c.crew, .officers = c.officers };
}

/// Whether `a` fires at `b` without being ordered to.
pub fn hostile(self: *const World, a: *const Entity, b: *const Entity) bool {
    // TimedGoRabid: a rabid craft and everything else are enemies.
    if ((a.rabid > 0 or b.rabid > 0) and a.id != b.id and a.team > 0 and b.team > 0 and !b.crewless()) return true;
    if (a.team <= 0 or b.team <= 0 or a.team == b.team) return false;
    if (self.dev.peace and (a.team == 1 or b.team == 1)) return false;
    if (a.team >= economy.max_teams or b.team >= economy.max_teams) return false;
    const ta: usize = @intCast(a.team);
    const tb: usize = @intCast(b.team);
    // A derelict is left alone (it can still be ordered).
    if (b.crewless()) return false;
    // A mission can take an object off a team's target list.
    if (b.untargetable_by & (@as(u16, 1) << @intCast(ta)) != 0) return false;
    return self.active[ta] and self.active[tb] and !self.allied[ta][tb] and !self.neutral[ta][tb];
}

/// Which teams take part, from the map's player slots: teams without a
/// used slot (scripted extras) are inactive. Alliances are not in the
/// map: they are the sides chosen before the match (`setAlliances`);
/// by default every team is on its own.
pub fn setDiplomacy(self: *World, slots: []const bzn.PlayerSlot) void {
    for (&self.active, 0..) |*a, i| {
        a.* = i < slots.len and !std.mem.eql(u8, slots[i].kind, "empty") and slots[i].kind.len > 0;
    }
}

/// Pre-match sides: `side[team]` is the side number of each team;
/// teams on the same side are allied.
pub fn setAlliances(self: *World, side: []const u8) void {
    for (0..economy.max_teams) |i| for (0..economy.max_teams) |j| {
        self.allied[i][j] = i == j or (i < side.len and j < side.len and side[i] == side[j]);
    };
}

/// CeaseFireMonitor::Simulate (0x65f7f0): at a minute left the
/// warning is due (topic 0x57), at none the end (topic 0x58).
pub fn updateCeaseFire(self: *World) void {
    if (self.cease_fire_over) return;
    const left = @max(self.cease_fire_until - @as(f32, @floatFromInt(self.tick)) * dt, 0);
    if (left == 0) {
        self.cease_fire_over = true;
    } else if (!self.cease_fire_warned and left <= 60) self.cease_fire_warned = true;
}

pub fn ceaseFire(self: *const World) bool {
    return !self.cease_fire_over;
}

/// GameTypeToTheDeath::CheckAll (0x47dad0) and GameTypeGeneral::
/// Simulate (0x47cf70). A team (with a start location: `active`) is
/// alive while it has a craft (ship or station) that is not derelict.
/// When every two alive teams are confirmed allies (with allied
/// victory), they are victorious and the game is over; the others
/// are vanquished. With no team alive the game is over without
/// victors.
pub fn checkToTheDeath(self: *World) void {
    var alive: u16 = 0;
    for (self.entities.items) |*e| {
        if (!e.alive or e.team <= 0 or e.team >= economy.max_teams) continue;
        const t = e.object_type orelse continue;
        if (t.kind != .ship and !types.isStation(t.kind)) continue;
        if (e.crewless()) continue;
        const team: usize = @intCast(e.team);
        if (!self.active[team]) continue;
        alive |= @as(u16, 1) << @intCast(team);
    }
    self.alive_teams = alive;
    if (alive == 0) {
        self.game_over = true;
        self.game_over_tick = self.tick;
        return;
    }
    for (1..economy.max_teams) |a| {
        if (alive & (@as(u16, 1) << @intCast(a)) == 0) continue;
        for (1..economy.max_teams) |b| {
            if (a == b or alive & (@as(u16, 1) << @intCast(b)) == 0) continue;
            if (!self.allied[a][b] or !self.allied[b][a]) return;
        }
    }
    self.victors = alive;
    self.game_over = true;
    self.game_over_tick = self.tick;
}
