//! Crew: status, boarding parties, transporting, recrewing, decommissioning
//! and recycling. World's methods for this live here; World (world.zig)
//! names each, so they are called as world.method() as before.

const std = @import("std");
const world = @import("world.zig");
const World = world.World;
const economy = @import("economy.zig");
const BoardingParty = world.BoardingParty;
const CrewStatus = world.CrewStatus;
const Entity = world.Entity;
const boarders_vision = world.boarders_vision;
const boarding_defence = world.boarding_defence;
const deconstruct_fraction = world.deconstruct_fraction;
const default_recycle_fraction = world.default_recycle_fraction;
const dt = world.dt;
const recycle_reach = world.recycle_reach;
const transporter_action_delay = world.transporter_action_delay;
const transporter_delay = world.transporter_delay;
const transporter_min_crew = world.transporter_min_crew;
const transporter_party = world.transporter_party;
const transporter_range = world.transporter_range;
const distance = World.distance;
const nearest = World.nearest;
const radiusOf = World.radiusOf;
const stop = World.stop;

pub fn orderDecommission(self: *World, id: u32) void {
    if (self.orderLocked(id)) return;
    const e = self.get(id) orelse return;
    if (!e.alive or !e.complete() or !e.can_decommission) return;
    // decom.odf: sourceNot = "planet".
    if (e.object_type) |t| if (t.kind == .planet) return;
    self.startDuty(e, .decommission);
}

/// Transport crew to `target_id`: reinforce a friendly ship or station,
/// or board an enemy whose shields are down.
pub fn orderTransport(self: *World, id: u32, target_id: u32) void {
    if (self.orderLocked(id)) return;
    const e = self.get(id) orelse return;
    const t = self.get(target_id) orelse return;
    if (!e.alive or !t.alive or id == target_id or e.crew < 2) return;
    if (!beamable(t) or beingRecycled(t) or !self.raceMayBeam(e, t)) return;
    self.startDuty(e, .transport);
    e.duty_target = target_id;
}

/// Craft::StopTransport (0x4c7b30): the transport button pressed
/// again.
pub fn stopTransport(self: *World, id: u32) void {
    const e = self.get(id) orelse return;
    if (e.duty != .transport) return;
    e.duty = .none;
    if (e.self_goal) self.clearGoal(e);
}

/// Recrew: a station takes crew from its team at its recrew rate
/// until full (the game's RecrewInterface).
pub fn recrew(self: *World, id: u32) void {
    const e = self.get(id) orelse return;
    if (!e.alive or e.movement.canMove() or e.crew >= maxCrew(e) or !e.can_recrew) return;
    e.recrewing = true;
}

/// Stops recrewing (pressing the lit Recrew button again).
pub fn stopRecrew(self: *World, id: u32) void {
    if (self.get(id)) |e| e.recrewing = false;
}

pub fn updateRecrew(self: *World, e: *Entity) void {
    if (!e.recrewing) return;
    const t = e.object_type orelse return;
    const team = self.teamResources(ownerTeam(e)) orelse {
        e.recrewing = false;
        return;
    };
    const take = @min(t.recrew_rate * dt, team.crew, @max(maxCrew(e) - e.crew, 0));
    team.crew -= take;
    e.crew += take;
    if (e.crew >= maxCrew(e) or team.crew <= 0) e.recrewing = false;
}

/// The ship's crew status by its race's crew fractions.
pub fn crewStatus(self: *const World, e: *const Entity) CrewStatus {
    const full = maxCrew(e);
    if (full <= 0 or e.team < 0 or e.team >= economy.max_teams) return .green;
    const rc = self.race_crew[@intCast(e.team)];
    const f = e.crew / full;
    return if (f < rc.red) .red else if (f < rc.yellow) .yellow else .green;
}

/// Repair time or weapon delay multiplier at the ship's crew status.
pub fn crewMultiplier(self: *const World, e: *const Entity, what: enum { repair, weapon }) f32 {
    if (e.team < 0 or e.team >= economy.max_teams) return 1;
    const rc = self.race_crew[@intCast(e.team)];
    return switch (self.crewStatus(e)) {
        .green => 1,
        .yellow => if (what == .repair) rc.repair_yellow else rc.weapon_yellow,
        .red => if (what == .repair) rc.repair_red else rc.weapon_red,
    };
}

/// Whose an object is for transporters and boarding: a colonised
/// planet is its colonists' (the original gives it their team).
pub fn ownerTeam(e: *const Entity) i32 {
    if (e.object_type) |t| if (t.kind == .planet and e.colonized_by >= 0) return e.colonized_by;
    return e.team;
}

/// Whether crew can be beamed to `t`: a crewed class, or a colonised
/// planet with colonists (Planet is a Craft with crew in the original).
/// Craft::CanStartTransportingTo (0x4c7bb0) less the range: whether
/// `e` could beam to `t` now. The target can take crew; an enemy's
/// shields are below 0.01; a friend has room for more; the race flags
/// allow it; it is not being recycled.
pub fn canBeamTo(self: *const World, e: *const Entity, t: *const Entity) bool {
    if (!t.alive or e.id == t.id or !beamable(t) or beingRecycled(t) or !self.raceMayBeam(e, t)) return false;
    const owner = ownerTeam(t);
    const own = ownerTeam(e);
    const friendly = owner == own or (owner > 0 and owner < economy.max_teams and own > 0 and own < economy.max_teams and self.allied[@intCast(own)][@intCast(owner)]);
    if (friendly) return t.crew < maxCrew(t);
    return t.shields < 0.01;
}

pub fn beamable(t: *const Entity) bool {
    if (maxCrew(t) > 0) return true;
    const pt = t.object_type orelse return false;
    return pt.kind == .planet and t.colonized_by >= 0 and t.crew >= 1;
}

/// CanStartTransportingTo's race checks: the target's race may be
/// beamed to, and to another team only if the sender's race may
/// commandeer.
pub fn raceMayBeam(self: *const World, e: *const Entity, t: *const Entity) bool {
    const n = economy.max_teams;
    const owner = ownerTeam(t);
    if (owner >= 0 and owner < n and !self.race_crew[@intCast(owner)].can_be_commandeered) return false;
    const own = ownerTeam(e);
    if (owner != own and own >= 0 and own < n and !self.race_crew[@intCast(own)].can_commandeer) return false;
    return true;
}

pub fn raceBoarding(self: *const World, team: i32) f32 {
    if (team < 0 or team >= economy.max_teams) return 0;
    return self.race_crew[@intCast(team)].boarding;
}

/// Full crew of an object: ships' maximumCrew, else its crewCost.
/// Craft::CheckDerelict (0x4c7790): with crew below 1 (and a crew to
/// have), the crew is set to 0 and the craft is derelict; one being
/// recycled (its deconstruction effect, Craft +0x234, set by
/// BeginRecycle) is destroyed instead (DestroyShip, vtable +0xf8).
/// A derelict's shields go to 0 (0x4c797a) and its systems are switched
/// off, so it can be boarded at once; with no crew they do not come
/// back (environment: no shield regeneration while crewless).
pub fn checkDerelict(self: *World, e: *Entity) void {
    if (e.crew >= 1 or maxCrew(e) <= 0) return;
    if (beingRecycled(e)) {
        self.destroy(e);
        return;
    }
    e.crew = 0;
    e.shields = 0;
}

pub fn maxCrew(e: *const Entity) f32 {
    const t = e.object_type orelse return 0;
    return if (t.max_crew > 0) t.max_crew else t.costs.crew;
}

pub fn updateDecommission(self: *World, e: *Entity) void {
    const t = e.object_type orelse return;
    if (e.movement.canMove()) {
        // The nearest own decommission facility recycles it.
        var yard: ?*Entity = null;
        var best: f32 = std.math.floatMax(f32);
        for (self.entities.items) |*o| {
            if (!o.alive or !o.complete() or o.team != e.team or o.id == e.id) continue;
            const ot = o.object_type orelse continue;
            if (!ot.decommission_facility) continue;
            const d = distance(e.position, o.position);
            if (d < best) {
                best = d;
                yard = o;
            }
        }
        if (yard) |y| if (best > recycle_reach) {
            if (e.goal == null or distance(e.goal.?, y.position) > 100) {
                self.setGoal(e, y.position);
                e.self_goal = true;
            }
            return;
        };
        if (e.goal != null) {
            self.clearGoal(e);
            e.speed = 0;
        }
    }
    e.duty_timer += dt;
    if (e.duty_timer < t.build_time * deconstruct_fraction) return;
    self.recycle(e);
}

/// How much of `e` is left while it is taken apart (1 down to 0), or
/// null when it is not being recycled.
pub fn recycleRemaining(e: *const Entity) ?f32 {
    if (!beingRecycled(e)) return null;
    const t = e.object_type orelse return null;
    const total = t.build_time * deconstruct_fraction;
    if (total <= 0) return 0;
    return std.math.clamp(1 - e.duty_timer / total, 0, 1);
}

/// At its shipyard (or in place, stations) with deconstruction under way.
pub fn beingRecycled(e: *const Entity) bool {
    return e.duty == .decommission and e.duty_timer > 0;
}

/// Removes `e` without an explosion, refunding part of its dilithium
/// and metal and returning its crew to the team.
pub fn recycle(self: *World, e: *Entity) void {
    const t = e.object_type orelse return;
    self.log.left(e.id, self.tick);
    if (self.teamResources(e.team)) |team| {
        team.dilithium += t.costs.dilithium * default_recycle_fraction;
        team.metal += t.costs.metal * default_recycle_fraction;
        team.crew += e.crew;
    }
    e.crew = 0;
    e.alive = false;
    e.recycled = true;
    e.speed = 0;
    self.clearGoal(e);
    e.attack = null;
    e.duty = .none;
}

pub fn updateTransport(self: *World, e: *Entity) void {
    const t = self.get(e.duty_target) orelse {
        e.duty = .none;
        return;
    };
    // A ship being taken apart at a shipyard cannot be beamed to
    // (CanStartTransportingTo: the craft's recycling yard is set).
    if (!t.alive or e.crew <= transporter_min_crew or beingRecycled(t)) {
        e.duty = .none;
        if (e.self_goal) self.clearGoal(e);
        return;
    }
    const reach = transporter_range + radiusOf(e) + radiusOf(t);
    if (distance(e.position, t.position) > reach) {
        if (e.movement.canMove() and (e.goal == null or distance(e.goal.?, t.position) > 150)) {
            self.setGoal(e, t.position);
            e.self_goal = true;
        }
        return;
    }
    if (e.goal != null and e.self_goal) {
        self.clearGoal(e);
        e.speed = 0;
    }
    if (self.sendParty(e, t, &e.duty_timer) == .stop) e.duty = .none;
}

/// Craft::TransporterSimulate: every TRANSPORTER_DELAY a party of crew
/// goes to `t` (in range). `.stop` when the transporter gives up.
pub fn sendParty(self: *World, e: *Entity, t: *Entity, timer: *f32) PartyState {
    const r = sendPartyStep(self, e, t, timer);
    e.transporting = if (r == .going) t.id else 0;
    return r;
}

const PartyState = enum { going, stop };

fn sendPartyStep(self: *World, e: *Entity, t: *Entity, timer: *f32) PartyState {
    timer.* -= dt;
    if (timer.* > 0) return .going;
    timer.* = transporter_delay;
    if (!self.raceMayBeam(e, t)) return .stop;
    // Keep enough crew aboard: no party that would take the ship below
    // its race's red crew status (Craft::TransporterSimulate compares
    // (crew - TRANSPORTER_MAX) / full crew with crewRedStatus).
    const full = maxCrew(e);
    // A planet's parties are its colonists'.
    const own = ownerTeam(e);
    const keep = if (own >= 0 and own < economy.max_teams) self.race_crew[@intCast(own)].red else 0.2;
    if (full > 0 and (e.crew - transporter_party) / full < keep) return .stop;
    const party = @min(transporter_party, e.crew - 1);
    const tteam = ownerTeam(t);
    // Craft::TransporterSimulate (0x4c7d40): with
    // disableShieldsOnTransport every party drops the transporter's
    // shields (a Disable of type 3), for TRANSPORTER_ACTION_DELAY on
    // an enemy; they stay down while it keeps transporting.
    const drop_shields = if (e.object_type) |x| x.disable_shields_on_transport else true;
    const friendly = tteam == own or (tteam > 0 and tteam < economy.max_teams and own > 0 and own < economy.max_teams and self.allied[@intCast(own)][@intCast(tteam)]);
    if (friendly) {
        // Friendly parties arrive at once.
        const move = @min(party, @max(maxCrew(t) - t.crew, 0));
        if (move <= 0) return .stop;
        e.crew -= move;
        t.crew += move;
        self.parties.append(self.gpa, .{ .from = e.id, .to = t.id }) catch {};
        if (drop_shields) {
            e.transport_shields_off = @max(e.transport_shields_off, transporter_delay + dt);
            e.shields = 0;
        }
        return .going;
    }
    // Enemies: shields down, and both sides able to board.
    if (t.shields >= 0.01) return .going;
    const own_type = e.object_type orelse return .stop;
    const strength = self.raceBoarding(own) * own_type.boarding_party_strength;
    if (strength <= 0 or self.raceBoarding(tteam) <= 0) return .stop;
    e.crew -= party;
    self.boarding.append(self.gpa, .{ .target = t.id, .team = own, .race = if (own_type.kind == .planet) "" else e.race(), .size = party, .strength = strength, .timer = transporter_action_delay }) catch {};
    self.parties.append(self.gpa, .{ .from = e.id, .to = t.id }) catch {};
    // The target's shields stay down for its shieldDelay.
    if (t.object_type) |x| {
        t.shield_wait = @max(t.shield_wait, x.shield_delay);
    }
    // The sender's shields drop while the party is in transit.
    if (drop_shields) {
        e.transport_shields_off = @max(e.transport_shields_off, transporter_action_delay, transporter_delay + dt);
        e.shields = 0;
    }
    return .going;
}

/// Boarding parties land: the party counts as size x (attackers'
/// strength / defenders' strength x 1.5) defenders; if that is all of
/// them the ship is taken and the survivors (converted back) crew it,
/// else that many defenders die (BoardingParty::Act).
pub fn updateBoarding(self: *World) void {
    var i: usize = 0;
    while (i < self.boarding.items.len) {
        const b = &self.boarding.items[i];
        b.timer -= dt;
        if (b.timer > 0) {
            i += 1;
            continue;
        }
        const party = self.boarding.swapRemove(i);
        const t = self.get(party.target) orelse continue;
        if (!t.alive) continue;
        const owner = ownerTeam(t);
        const planet = if (t.object_type) |x| x.kind == .planet else false;
        // Already taken (an earlier party): they join the crew.
        if (owner == party.team) {
            t.crew = @min(t.crew + party.size, @max(maxCrew(t), t.crew));
            continue;
        }
        // The boarders' team sees the ship for a while
        // (BoardingParty::Act: TimedGiveVision, 5 s).
        if (party.team >= 0 and party.team < economy.max_teams) {
            t.granted |= @as(u16, 1) << @intCast(party.team);
            t.granted_timer = @max(t.granted_timer, boarders_vision);
        }
        const tt_ = t.object_type orelse continue;
        const defence = self.raceBoarding(owner) * tt_.boarding_party_strength * boarding_defence;
        if (defence <= 0) continue;
        const ratio = party.strength / defence;
        const effective = party.size * ratio;
        if (t.crew <= effective) {
            const survivors = @max((effective - t.crew) / ratio, 1);
            if (planet) {
                // BoardingParty::mTakePossession of a planet: its old
                // owners hear ColonyLost (and lose a colony in the
                // log), the captors PlanetConquered (a colony).
                self.say(.ColonyLost, t);
                self.log.add(.planets_lost, owner, 1);
                t.colonized_by = party.team;
                self.log.add(.planets_colonized, party.team, 1);
                self.log.colonised(self.gpa, party.team, self.tick);
                t.crew = survivors;
                self.sayAt(.PlanetConquered, party.team, t.position, 0);
                continue;
            }
            // DebriefingData::ChangeShipTeam: lost to its old team,
            // a new craft of the captors'.
            self.log.captured(self.gpa, t.id, self.tick, party.team);
            t.team = party.team;
            World.classShields(t);
            if (party.race.len > 0) t.race_override = party.race;
            t.crew = survivors;
            t.attack = null;
            t.attack_ordered = false;
            t.duty = .none;
            t.recrewing = false;
            self.leaveGroup(t);
            self.clearGoal(t);
            t.post = null;
        } else t.crew -= effective;
    }
}

/// Teams' crew (Team +0x10c) grows up to their capacity (+0x110):
/// STARTING_CREW_CAPACITY plus `maxCrewGain` of every starbase they own
/// (Starbase::SetTeam 0x4bda70 / ClearTeam 0x4bda30 add and take it away
/// through Team::AddCrewCapacity) and of every planet they hold
/// (Planet::SetTeam 0x4b4da0). Every finished starbase adds the race's
/// `crewAccumulationRate` per second for as long as it stands
/// (Starbase::Simulate 0x4bdb10 → Team::AddCrew 0x4974b0, which stops at
/// the capacity); colonies add theirs in updateColonies.
pub fn crewCapacity(self: *const World) [economy.max_teams]f32 {
    var capacity: [economy.max_teams]f32 = @splat(self.base_crew_capacity);
    for (self.entities.items) |*e| {
        if (!e.alive) continue;
        const t = e.object_type orelse continue;
        if (t.class_kind == .starbase and e.team > 0 and e.team < economy.max_teams) {
            capacity[@intCast(e.team)] += t.crew_gain;
        } else if (t.kind == .planet and e.colonized_by > 0 and e.colonized_by < economy.max_teams) {
            capacity[@intCast(e.colonized_by)] += t.crew_gain;
        }
    }
    return capacity;
}

pub fn updateCrew(self: *World) void {
    const capacity = crewCapacity(self);
    for (self.entities.items) |*e| {
        if (!e.alive or !e.complete() or e.team <= 0 or e.team >= economy.max_teams) continue;
        const t = e.object_type orelse continue;
        if (t.class_kind != .starbase) continue;
        const team = self.teamResources(e.team) orelse continue;
        const room = capacity[@intCast(e.team)] - team.crew;
        if (room <= 0) continue;
        const amount = @min(self.crew_rate[@intCast(e.team)] * dt, room);
        team.crew += amount;
        self.log.add(.crew_enlisted, e.team, amount);
    }
}
