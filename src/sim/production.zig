//! Production: the tech tree, build queues and paying for them, station
//! construction, research upgrades. World's methods for this live here;
//! World (world.zig) names each, so they are called as world.method() as
//! before.

const std = @import("std");
const world = @import("world.zig");
const World = world.World;
const fmath = @import("fmath.zig");
const Allocator = std.mem.Allocator;
const tt = @import("../formats/tt.zig");
const types = @import("types.zig");
const economy = @import("economy.zig");
const debrief = @import("debrief.zig");
const Entity = world.Entity;
const ObjectType = world.ObjectType;
const Shortfall = world.Shortfall;
const TeamUpgrades = world.TeamUpgrades;
const Topic = world.Topic;
const construct_reach = world.construct_reach;
const craftClass = world.craftClass;
const dt = world.dt;
const makeEntity = world.makeEntity;
const max_queue = world.max_queue;
const shipName = world.shipName;
const BuildError = World.BuildError;
const Landmark = World.Landmark;
const distance = World.distance;
const nearest = World.nearest;
const order = World.order;
const ownerTeam = World.ownerTeam;
const radiusOf = World.radiusOf;
const spawn = World.spawn;

/// Whether `team` meets the tech tree's requirements for `odf_name`:
/// every required ODF exists for the team, finished and alive.
pub fn techAllows(self: *const World, team: i32, odf_name: []const u8) bool {
    if (self.dev.tech_all) return true;
    const tree = self.tech orelse return true;
    // TechnologyTree::Available: possible, and the requirements met.
    if (!possibleIn(tree, odf_name, 0)) return false;
    const entry = tree.get(odf_name) orelse return true;
    switch (entry.requirement) {
        .impossible, .impossible_keep_dependants => return false,
        .requires => |names| for (names) |need| {
            const want = stem(need);
            for (self.entities.items) |*o| {
                if (o.team == team and o.alive and o.complete() and std.ascii.eqlIgnoreCase(stem(o.odf), want)) break;
            } else return false;
        },
    }
    return true;
}

/// The first requirement of `odf_name` the team has not finished
/// (as techAllows checks them), or null when none is missing.
pub fn techNeed(self: *const World, team: i32, odf_name: []const u8) ?[]const u8 {
    const tree = self.tech orelse return null;
    const entry = tree.get(odf_name) orelse return null;
    switch (entry.requirement) {
        .impossible, .impossible_keep_dependants => return null,
        .requires => |names| for (names) |need| {
            const want = stem(need);
            for (self.entities.items) |*o| {
                if (o.team == team and o.alive and o.complete() and std.ascii.eqlIgnoreCase(stem(o.odf), want)) break;
            } else return want;
        },
    }
    return null;
}

/// Whether the team's tech tree lets `odf_name` be built at all
/// (TechnologyTree::Possible 0x498cd0): not -1 or -2 itself, and not
/// depending on a -1 item (mMakeMeAndAllDependentOnMeImpossible
/// 0x4992e0). Build buttons of impossible items stay empty
/// (Producer::UpdateBuildButtons 0x4b8c40).
pub fn techPossible(self: *const World, team: i32, odf_name: []const u8) bool {
    _ = team;
    if (self.dev.tech_all) return true;
    const tree = self.tech orelse return true;
    return possibleIn(tree, odf_name, 0);
}

/// TechnologyTree::ShowDependencies (0x49a500, mShowDependencies
/// 0x49a5e0): what `odf_name` still needs, for the build button's
/// verbose tooltip. Nothing when it is available. Otherwise its
/// requirements the team has none of, depth first: each is listed once,
/// and one that is itself available ends its branch; an impossible
/// item lists nothing below it. Requirements the team has (possible,
/// one or more existing) are skipped. Returns how many names went
/// into `out` (tree names, ".odf" kept as written).
pub fn techNeeds(self: *const World, team: i32, odf_name: []const u8, out: [][]const u8) usize {
    if (self.dev.tech_all) return 0;
    const tree = self.tech orelse return 0;
    if (self.techAllows(team, odf_name)) return 0;
    var n: usize = 0;
    self.techNeedsOf(tree, team, odf_name, out, &n, 0);
    return n;
}

pub fn techNeedsOf(self: *const World, tree: *const tt.TechTree, team: i32, odf_name: []const u8, out: [][]const u8, n: *usize, depth: u8) void {
    if (depth > 0) {
        for (out[0..n.*]) |seen| if (std.ascii.eqlIgnoreCase(stem(seen), stem(odf_name))) return;
        if (n.* == out.len) return;
        out[n.*] = odf_name;
        n.* += 1;
        if (self.techAllows(team, odf_name)) return;
    }
    if (depth >= 16 or !possibleIn(tree, odf_name, 0)) return;
    const entry = tree.get(odf_name) orelse return;
    const names = switch (entry.requirement) {
        .requires => |r| r,
        else => return,
    };
    for (names) |need| {
        if (possibleIn(tree, need, 0) and self.teamHas(team, need)) continue;
        self.techNeedsOf(tree, team, need, out, n, depth + 1);
    }
}

/// Whether `team` has a finished, living `odf_name`.
pub fn teamHas(self: *const World, team: i32, odf_name: []const u8) bool {
    const want = stem(odf_name);
    for (self.entities.items) |*o| {
        if (o.team == team and o.alive and o.complete() and std.ascii.eqlIgnoreCase(stem(o.odf), want)) return true;
    }
    return false;
}

pub fn possibleIn(tree: *const tt.TechTree, odf_name: []const u8, depth: u8) bool {
    const entry = tree.get(odf_name) orelse return true;
    switch (entry.requirement) {
        .impossible, .impossible_keep_dependants => return false,
        .requires => |names| {
            if (depth >= 16) return true;
            for (names) |need| {
                const dep = tree.get(need) orelse continue;
                if (dep.requirement == .impossible) return false;
                if (!possibleIn(tree, need, depth + 1)) {
                    // A -2 further down does not block.
                    if (dep.requirement != .impossible_keep_dependants) return false;
                }
            }
        },
    }
    return true;
}

pub fn stem(name: []const u8) []const u8 {
    return if (std.ascii.endsWithIgnoreCase(name, ".odf")) name[0 .. name.len - 4] else name;
}

/// Queues `odf_name` at builder `id`, paying its cost now.
pub fn queueBuild(self: *World, table: *types.Table, id: u32, odf_name: []const u8) (BuildError || Allocator.Error)!void {
    const e = self.get(id) orelse return error.NotABuilder;
    const bt = e.object_type orelse return error.NotABuilder;
    if (!e.alive or bt.build_items.len == 0 or !e.complete() or (e.movement.canMove() and !buildsInPlace(bt))) return error.NotABuilder;
    // Planets build only once colonised, for the colonists' team.
    if (bt.kind == .planet and e.colonized_by < 0) return error.NotABuilder;
    const owner = builderTeam(e);
    for (bt.build_items) |item| {
        if (std.ascii.eqlIgnoreCase(item, odf_name)) break;
    } else return error.NotBuildable;
    const n = e.queueLen();
    if (n == max_queue) return error.QueueFull;
    // An embryo turns into one thing.
    if (bt.evolver and n > 0) return error.QueueFull;
    if (!self.techPossible(owner, odf_name)) return error.NotBuildable;
    if (!self.techAllows(owner, odf_name)) return error.Locked;
    const t = try table.get(odf_name);
    if (t.missing) return error.NotBuildable;
    // One shield per planet (Planet::UpdateBuildButtons disables the
    // button once it stands).
    if (t.kind == .planet_shield and !shieldBuildable(e)) return error.NotBuildable;
    // A research station researches each pod once: not while it is
    // being researched, nor once the station has it.
    if (t.research_pod and (self.podResearched(e.id, t) or e.queues(t))) return error.NotBuildable;
    // Queued whatever it costs: it is paid when it starts
    // (Producer::StartBuild), and waits until then.
    if (self.teamResources(owner) == null) return error.CannotAfford;
    e.queue[n] = t;
    // Evolver::StartBuild: the embryo stops and holds its place while
    // it grows.
    if (bt.evolver) {
        e.goal = null;
        e.attack = null;
        e.speed = 0;
    }
}

/// ResearchStation::IsItemBuildable (0x4ba4a0): the station already has
/// this pod.
pub fn podResearched(self: *const World, station: u32, t: *const ObjectType) bool {
    for (self.entities.items) |*o| {
        if (o.alive and o.research_station == station and o.object_type == t) return true;
    }
    return false;
}

/// Ships that build where they are, like a shipyard: Species 8472's
/// embryos and mothership.
pub fn buildsInPlace(t: *const ObjectType) bool {
    return t.evolver or t.builder_ship;
}

/// Whether an embryo of type `builder` grows into `item` at a site the
/// player picks, like a construction ship's station (Evolver::GetAction
/// 0x4b0460 answers a build mode at a map position with the build
/// action, as ConstructionRig::GetAction does), rather than where it
/// is: the stations, not the ships (the transmuter is a mining ship).
pub fn evolvesAtSite(builder: *const ObjectType, item: *const ObjectType) bool {
    return builder.evolver and !item.movement.canMove();
}

/// An embryo growing into something.
pub fn evolving(e: *const Entity) bool {
    const t = e.object_type orelse return false;
    return t.evolver and e.queue[0] != null;
}

/// The team a builder builds for: a planet's colonists, else its own.
pub fn builderTeam(e: *const Entity) i32 {
    if (e.object_type) |t| if (t.kind == .planet) return e.colonized_by;
    return e.team;
}

/// Whether a planet shield may still be queued at `e`: none built
/// and none queued.
pub fn shieldBuildable(e: *const Entity) bool {
    if (e.planet_shield) return false;
    for (e.queue) |q| if (q) |qt| if (qt.kind == .planet_shield) return false;
    return true;
}

/// Cancels the last queued item and refunds it.
pub fn cancelBuild(self: *World, id: u32) void {
    const e = self.get(id) orelse return;
    const n = e.queueLen();
    if (n == 0) return;
    self.cancelBuildAt(id, n - 1);
}

/// Cancels queue entry `index` and refunds it; later entries move up.
/// Cancelling the item in progress restarts the next one from zero.
pub fn cancelBuildAt(self: *World, id: u32, index: usize) void {
    const e = self.get(id) orelse return;
    const n = e.queueLen();
    if (index >= n) return;
    // Only the item building has been paid for.
    if (index == 0 and e.build_paid) {
        if (self.teamResources(builderTeam(e))) |team| team.add(self.teamCost(builderTeam(e), e.queue[0].?));
        e.build_paid = false;
        if (e.object_type.?.evolver) self.building.append(self.gpa, .{ .kind = .embryo_cancel, .builder = e.id, .object = 0 }) catch {};
        // Producer::CancelBuild; ResearchStation::CancelBuild.
        const item = e.queue[0].?;
        if (!e.object_type.?.evolver) {
            if (e.object_type.?.kind == .research and item.research_pod) {
                self.say(if (item.ship_upgrade) .ShipUpgradeCancelled else .ResearchCancelled, e);
            } else self.say(.ConstructionCancelled, e);
        }
    }
    var i = index;
    while (i + 1 < n) : (i += 1) e.queue[i] = e.queue[i + 1];
    e.queue[n - 1] = null;
    if (index == 0) e.build_progress = 0;
}

/// Stop order: drop the move goal, an ordered attack, mining and a
/// construction job (refunded if the station was not placed yet).
pub fn stop(self: *World, id: u32) void {
    const e = self.get(id) orelse return;
    if (!e.alive or e.duty == .land or e.priority_repair) return;
    self.clearGoal(e);
    e.attack = null;
    e.attack_ordered = false;
    e.mine_state = .off;
    e.trade_leg = .off;
    self.dropJob(e);
    e.duty = .none;
    e.self_goal = false;
    e.post = null;
    self.leaveGroup(e);
}

pub fn updateBuild(self: *World, e: *Entity) void {
    const t = e.queue[0] orelse return;
    // Producer::Simulate tries StartBuild until the team can pay.
    if (!e.build_paid) {
        if (!self.tryPay(builderTeam(e), t, e.id)) return;
        e.build_paid = true;
        if (e.object_type.?.evolver) self.building.append(self.gpa, .{ .kind = .embryo_begin, .builder = e.id, .object = 0 }) catch {};
        // Shipyard::StartBuild (starbases are shipyards too) and
        // ResearchStation::StartBuild.
        switch (e.object_type.?.kind) {
            .shipyard, .starbase => self.say(.ShipConstructionBegin, e),
            .research => if (t.research_pod) self.say(if (t.ship_upgrade) .ShipUpgradeBegin else .ResearchBegin, e),
            else => {},
        }
        e.build_progress = 0;
    }
    e.build_progress += dt * self.buildRate(builderTeam(e), t);
    if (e.build_progress < t.build_time) return;
    if (t.kind == .planet_shield) {
        // Planet::FinishBuild: the planet's shields come up at the
        // shield's hitPoints; no object is made.
        e.planet_shield = true;
        e.max_shields = t.planet_shield_points;
        e.shields = t.planet_shield_points;
        self.say(.PlanetaryShields, e);
        self.logSpent(builderTeam(e), t);
        std.mem.copyForwards(?*const ObjectType, e.queue[0 .. max_queue - 1], e.queue[1..]);
        e.queue[max_queue - 1] = null;
        e.build_progress = 0;
        e.build_paid = false;
        return;
    }
    if (e.object_type.?.evolver) return self.finishEvolve(e, t);
    // Done: place it in front of the builder and send it a bit further.
    const fx = fmath.sin(e.heading);
    const fz = fmath.cos(e.heading);
    var n = makeEntity(t, e.team, .{ e.position[0] + fx * 200, e.position[1], e.position[2] + fz * 200 }, e.heading, "built");
    // Producer::FinishBuild (0x4b9139): the builder's alert and both
    // autonomies.
    n.alert = e.alert;
    n.move_autonomy = e.move_autonomy;
    n.special_autonomy = e.special_autonomy;
    if (t.research_pod) {
        // ResearchStation::CreatePod: on the first free pod hardpoint,
        // attached to the station.
        n.research_station = e.id;
        n.goal = null;
        n.position = e.position;
        const hps = e.object_type.?.pod_hardpoints;
        var slot: usize = 0;
        while (slot < hps.len) : (slot += 1) {
            for (self.entities.items) |*o| {
                if (o.alive and o.research_station == e.id and o.pod_slot == slot) break;
            } else break;
        }
        if (slot < hps.len) {
            n.pod_slot = @intCast(slot);
            if (self.hardpoint_at) |f| if (f(self, e.id, hps[slot])) |p| {
                n.position = p;
            };
        }
    }
    if (!t.research_pod and t.movement.canMove()) self.startExit(e, &n);
    // Every new ship, freighters too, goes to the rally point
    // (OutputQueueManager::mOutputCraft 0x53a500: AiCommand 0x21) and
    // stops there. Only a computer player's idle freighter then mines
    // (CraftProcess::Stop 0x4341f0, IsAIControlled; ai.zig's idle rule).
    if (t.movement.canMove()) {
        n.goal = if (e.rally) |r| .{ r[0], n.position[1], r[2] } else if (n.exit_from != 0)
            .{ n.exit_point[0] + n.exit_dir[0] * 150, n.position[1], n.exit_point[2] + n.exit_dir[2] * 150 }
        else
            .{ n.position[0] + fx * 250, n.position[1], n.position[2] + fz * 250 };
    }
    // Out of the building first, then on to the rally point.
    if (n.exit_from != 0) {
        n.exit_goal = n.goal;
        n.goal = null;
    }
    const new_id = self.next_id + @as(u32, @intCast(self.spawned.items.len));
    self.spawned.append(self.gpa, n) catch return;
    self.built_count += 1;
    self.logSpent(e.team, t);
    self.building.append(self.gpa, .{ .kind = .produced, .builder = e.id, .object = new_id }) catch {};
    // Shipyard::FinishBuild (about the new ship), ResearchStation::
    // FinishBuild (about the pod).
    switch (e.object_type.?.kind) {
        .shipyard, .starbase => self.sayAt(.ShipConstructionComplete, e.team, n.position, new_id),
        .research => if (t.research_pod) self.sayAt(if (t.ship_upgrade) .ShipUpgradeComplete else .ResearchComplete, e.team, n.position, new_id),
        else => {},
    }
    std.mem.copyForwards(?*const ObjectType, e.queue[0 .. max_queue - 1], e.queue[1..]);
    e.queue[max_queue - 1] = null;
    e.build_progress = 0;
    e.build_paid = false;
}

/// Producer::FinishBuild (0x4b8f50): the new craft is made at the
/// builder's `buildHardpoint` (Producer::GetConstructionMatrix: the
/// node's world transform; without it a point 1.5 radii out in
/// front), facing the node's way; Shipyard::FinishBuild puts it in
/// the output queue (OutputQueueManager::Simulate 0x53a200), which
/// slides it straight on at 2.5 x its speed until it is past the
/// point 1.1 x (its radius + the builder's) further, then sends it
/// to the rally point.
pub fn startExit(self: *World, b: *const Entity, n: *Entity) void {
    const bt = b.object_type orelse return;
    var dir: [3]f32 = .{ fmath.sin(b.heading), 0, fmath.cos(b.heading) };
    var at: [3]f32 = undefined;
    var found = false;
    if (self.hardpoint_at) |f| if (f(self, b.id, bt.build_hardpoint)) |p| {
        at = p;
        found = true;
        if (self.hardpoint_dir) |g| if (g(self, b.id, bt.build_hardpoint)) |d| {
            dir = d;
        };
    };
    if (!found) for (0..3) |k| {
        at[k] = b.position[k] + dir[k] * radiusOf(b) * 1.5;
    };
    const reach = 1.1 * (radiusOf(n) + radiusOf(b));
    n.position = at;
    n.heading = fmath.atan2(dir[0], dir[2]);
    n.exit_from = b.id;
    n.exit_dir = dir;
    for (0..3) |k| n.exit_point[k] = at[k] + dir[k] * reach;
}

/// Queues move a ship at 2.5 x its combat speed (cCraftControl +0x4,
/// set by SetCombatSpeed).
pub fn queueSpeed(e: *const Entity) f32 {
    const m = e.movement;
    const base = if (m.combat_speed > 0) m.combat_speed else m.max_speed;
    return @max(base, 4) * 2.5;
}

/// OutputQueueManager::Simulate: on along the way out until past the
/// exit point (or the building is gone), then off to its goal.
pub fn updateExit(self: *World, e: *Entity) void {
    const speed = queueSpeed(e);
    for (0..3) |k| e.position[k] += e.exit_dir[k] * speed * dt;
    e.speed = speed;
    var ahead: f32 = 0;
    for (0..3) |k| ahead += (e.exit_point[k] - e.position[k]) * e.exit_dir[k];
    const b = self.getConst(e.exit_from);
    if (ahead > 0 and b != null and b.?.alive) return;
    e.exit_from = 0;
    e.speed = e.movement.max_speed;
    // Its post is out here, not where it was made or repaired; sent on
    // (to the rally point), it has none until it stops, as after a move
    // order: an old post would call it back when it arrives in a crowd.
    e.post = e.position;
    if (e.goal == null and e.attack == null) if (e.exit_goal) |g| {
        self.setGoal(e, g);
        e.post = null;
    };
    e.exit_goal = null;
}

/// ComputerVoice::Say about `e`.
/// ComputerVoice::Say about `e`, heard by its owner (a planet's
/// colonists).
pub fn say(self: *World, topic: Topic, e: *const Entity) void {
    self.sayAt(topic, ownerTeam(e), e.position, e.id);
}

pub fn sayAt(self: *World, topic: Topic, team: i32, at: [3]f32, entity: u32) void {
    self.announcements.append(self.gpa, .{ .topic = topic, .team = team, .at = at, .entity = entity }) catch {};
}

/// Producer::StartBuild's check (0x4b8180), in its order: dilithium,
/// officer vacancies, crew, latinum, metal, biomatter. Pays and
/// returns true, or records the first shortfall.
pub fn tryPay(self: *World, team: i32, t: *const ObjectType, builder: u32) bool {
    const res = self.teamResources(team) orelse return false;
    const c = self.teamCost(team, t);
    const short: ?@FieldType(Shortfall, "what") = if (res.dilithium < c.dilithium) .dilithium else if (c.officers > 0 and res.officers < c.officers) .officers else if (res.crew < c.crew) .crew else if (res.latinum < c.latinum) .latinum else if (res.metal < c.metal) .metal else if (res.biomatter < c.biomatter) .biomatter else null;
    const e = self.get(builder);
    if (short) |w| {
        // Announced once per item and resource, not every retry.
        const bit = @as(u8, 1) << @as(u3, @intCast(@backingInt(w)));
        if (e) |b| {
            if (b.shortfall_item != t) {
                b.shortfall_item = t;
                b.shortfall_said = 0;
            }
            if (b.shortfall_said & bit != 0) return false;
            b.shortfall_said |= bit;
        }
        self.shortfalls.append(self.gpa, .{ .team = team, .builder = builder, .what = w }) catch {};
        return false;
    }
    if (e) |b| {
        b.shortfall_item = null;
        b.shortfall_said = 0;
    }
    res.sub(c);
    return true;
}

/// Evolver::FinishBuild (0x4b0fd0): what the embryo built takes its
/// place, level, facing its way, and keeps its name; the embryo is
/// gone (neither lost nor recycled in the Admiral's Log).
pub fn finishEvolve(self: *World, e: *Entity, t: *const ObjectType) void {
    var n = makeEntity(t, e.team, e.position, e.heading, "built");
    n.name = e.name;
    if (t.miner != null) n.mine_state = .to_moon;
    const new_id = self.next_id + @as(u32, @intCast(self.spawned.items.len));
    self.spawned.append(self.gpa, n) catch return;
    self.built_count += 1;
    self.logSpent(e.team, t);
    self.building.append(self.gpa, .{ .kind = .produced, .builder = e.id, .object = new_id }) catch {};
    e.queue = @splat(null);
    e.build_progress = 0;
    self.log.landed(e.id);
    e.crew = 0;
    e.alive = false;
    e.recycled = true;
    e.speed = 0;
}

pub fn landmarkOf(self: *const World, e: *const Entity) Landmark {
    var best: ?*const Entity = null;
    var best_d: f32 = std.math.inf(f32);
    for (self.entities.items) |*p| {
        const t = p.object_type orelse continue;
        if (t.kind != .planet) continue;
        const d = distance(p.position, e.position);
        if (d < best_d) {
            best_d = d;
            best = p;
        }
    }
    const p = best orelse return .{ .id = debrief.map_landmark, .place = self.battle_place };
    const name = shipName(p);
    return .{ .id = p.id, .place = if (name.len > 0) name else p.object_type.?.unit_name };
}

/// SaveCurrentStrength: each team's crafts' cost, every snapshot
/// interval.
pub fn snapshotStrength(self: *World) void {
    if (self.tick % self.log.snapshot_interval != 0) return;
    var strength: [debrief.max_teams]u32 = @splat(0);
    for (self.entities.items) |*e| {
        if (!e.alive or e.team <= 0 or e.team >= debrief.max_teams or craftClass(e) == null) continue;
        const c = e.object_type.?.costs;
        strength[@intCast(e.team)] += @intFromFloat(@max(c.dilithium + c.metal + c.latinum + c.biomatter, 0));
    }
    self.log.snapshot(self.gpa, self.tick, strength);
}

/// Producer::FinishBuild: what a finished build cost, and its crew.
pub fn logSpent(self: *World, team: i32, t: *const ObjectType) void {
    self.log.add(.dilithium_spent, team, t.costs.dilithium);
    self.log.add(.metal_spent, team, t.costs.metal);
    self.log.add(.latinum_spent, team, t.costs.latinum);
    self.log.add(.biomatter_spent, team, t.costs.biomatter);
    self.log.add(.crew_assigned, team, t.costs.crew);
}

pub fn updateConstruction(self: *World, e: *Entity) void {
    if (e.job == null) return;
    if (e.object_type.?.evolver) return evolveAtSite(self, e);
    const j = &e.job.?;
    const t = j.object_type;
    if (j.station == null) {
        if (!self.approach(e, j.site, construct_reach, false)) return;
        // ConstructionRig::StartBuild: paid on arrival; if it cannot
        // be, the order is dropped (PopBuildQueueItem).
        if (!j.paid) {
            if (!self.tryPay(e.team, t, e.id)) {
                e.job = null;
                return;
            }
            j.paid = true;
        }
        // Place the station; it gets the id spawn() will hand out.
        const station_id = self.next_id + @as(u32, @intCast(self.spawned.items.len));
        var station = makeEntity(t, e.team, j.site, if (j.orbit) |ob| ob.angle else 0, "constructed");
        station.orbit = j.orbit;
        station.health = t.max_health * 0.1;
        station.shields = 0;
        station.construction = 0;
        self.spawned.append(self.gpa, station) catch return;
        j.station = station_id;
        self.building.append(self.gpa, .{ .kind = .started, .builder = e.id, .object = station_id }) catch {};
        // ConstructionRig::StartBuild (0x4afc90): the doors open.
        self.playAnim(e, .once);
        self.say(.FacilityConstructionBegin, e);
        return;
    }
    const st = self.get(j.station.?) orelse {
        e.job = null;
        return;
    };
    if (!st.alive) {
        e.job = null;
        return;
    }
    // Keep building only while close by.
    if (distance(e.position, st.position) > construct_reach * 1.5) {
        _ = self.approach(e, st.position, construct_reach, false);
        return;
    }
    const step_fraction = if (t.build_time > 0) dt * self.buildRate(e.team, t) / t.build_time else 1;
    st.construction = @min(st.construction + step_fraction, 1);
    st.health = @min(st.health + t.max_health * 0.9 * step_fraction, t.max_health);
    if (st.complete()) {
        st.shields = t.max_health;
        self.built_count += 1;
        self.logSpent(e.team, t);
        self.building.append(self.gpa, .{ .kind = .finished, .builder = e.id, .object = st.id }) catch {};
        // WorkerBeeHasReturned (0x4b0170): the doors close.
        self.playAnim(e, .back);
        // ConstructionRig::FinishBuild: about the new station.
        self.say(.FacilityConstructionComplete, st);
        e.job = null;
        self.freeFreighter(st);
    }
}

/// How close an embryo comes to the site it was ordered to before it
/// settles on it.
const evolve_reach: f32 = 20;

/// An embryo ordered to grow into a station somewhere (CraftProcess::
/// Build 0x4355d0): it goes there; on arrival the site must still be
/// clear of everything but itself (GameObjectClass::CanPlaceHere). If
/// it is, it settles on the site and evolves there as it would in
/// place (Producer::StartBuild; Evolver::GetConstructionMatrix is the
/// embryo's own, so the station stands where it is). If not, the
/// computer voice says CantBuildThere (topic 0x12) and the order ends.
fn evolveAtSite(self: *World, e: *Entity) void {
    const j = e.job.?;
    if (!self.approach(e, j.site, evolve_reach, false)) return;
    e.job = null;
    const clear = blk: {
        var g = (self.placementGrid(self.gpa) catch null) orelse break :blk true;
        defer g.deinit();
        break :blk self.canPlace(&g, j.object_type, j.site, e.id);
    };
    if (!clear) {
        self.say(.CantBuildThere, e);
        return;
    }
    e.position[0] = j.site[0];
    e.position[2] = j.site[2];
    e.queue = @splat(null);
    e.queue[0] = j.object_type;
    e.build_paid = false;
    e.build_progress = 0;
    e.goal = null;
    e.attack = null;
    e.speed = 0;
}

/// MiningStation::OnFinalBuild -> BuildFreighter (0x4b4500): a newly
/// built mining station makes its `freighterName` at its dock, for its
/// team, and sends it mining (AiCommand 10 with the station); the
/// freighter's crew comes out of the station's.
pub fn freeFreighter(self: *World, st: *Entity) void {
    const t = st.object_type orelse return;
    if (t.freighter_name.len == 0) return;
    const table = self.table orelse return;
    const ft = table.get(t.freighter_name) catch return;
    if (ft.missing) return;
    var f = makeEntity(ft, st.team, st.position, st.heading, "free freighter");
    f.dock = st.id;
    if (ft.miner != null) f.mine_state = .to_moon;
    st.crew = @max(st.crew - f.crew, 0);
    self.spawned.append(self.gpa, f) catch return;
}

/// Orbital processing facilities extract metal from the nearest planet
/// within reach: the planet's `miningRate` x (1 + `miningMultiplier`)
/// per second while its metal lasts, then the trickle fraction of that
/// (assumption: the ODFs give the numbers but not the formula).
/// Team::CreateUpgradePod / SetUpgradeModifier / DestroyUpgradePod: an
/// upgrade holds while a pod of its level stands. Shields: level 2 the
/// absorption divisor, level 3 maximum shields; engines: speed; weapon
/// control: level 2 damage, level 3 shot delay; sensors: the highest
/// level's multiplier from level 2 (CraftClass::GetScanRange). With two
/// pods for one effect the higher level's counts (the original keeps
/// the last one made).
pub fn updateUpgrades(self: *World) void {
    var best: [economy.max_teams][5][4]u8 = @splat(@splat(@splat(0)));
    const before = self.upgrades;
    self.upgrades = @splat(.{});
    for (self.entities.items) |*e| {
        if (!e.alive or !e.complete() or e.team < 0 or e.team >= economy.max_teams) continue;
        const t = e.object_type orelse continue;
        if (!t.ship_upgrade) continue;
        const sys = t.upgrade_system orelse continue;
        const up = &self.upgrades[@intCast(e.team)];
        const m = t.upgrade_multiplier;
        const lv = t.upgrade_level;
        const slot: usize = switch (sys) {
            0 => if (lv == 2) 0 else if (lv == 3) 1 else continue,
            1 => 0,
            2 => if (lv == 2) 0 else if (lv == 3) 1 else continue,
            3, 4 => if (lv >= 2) 0 else continue,
            else => continue,
        };
        const seen = &best[@intCast(e.team)][sys][slot];
        if (lv < seen.*) continue;
        seen.* = lv;
        switch (sys) {
            0 => if (slot == 0) {
                up.shield_div = m;
            } else {
                up.max_shields = m;
            },
            1 => up.speed = m,
            2 => if (slot == 0) {
                up.damage = m;
            } else {
                up.shot_delay = m;
            },
            3 => up.crew_loss = m,
            else => up.scan = m,
        }
    }
    // Team::UpdateCraftShields: the team's crafts take the new maximum.
    for (self.entities.items) |*e| {
        if (!e.alive or e.team < 0 or e.team >= economy.max_teams) continue;
        const ti: usize = @intCast(e.team);
        if (before[ti].max_shields == self.upgrades[ti].max_shields) continue;
        classShields(e);
        e.shields = @min(e.shields, self.maxShields(e));
    }
}

pub fn teamUpgrades(self: *const World, team: i32) TeamUpgrades {
    if (team < 0 or team >= economy.max_teams) return .{};
    return self.upgrades[@intCast(team)];
}

/// Team::AddUnit (0x497ea0) and UpdateCraftShields (0x498310): a craft that
/// joins a team or gets an upgrade has its class's shields from then on, no
/// longer the map's or a script's. Planets keep their own.
pub fn classShields(e: *Entity) void {
    if (e.object_type) |t| if (t.kind == .planet) return;
    e.max_shields = 0;
}

/// CraftClass::GetMaxShields: the class's shields x the team's upgrade
/// (planet shields as they are).
pub fn maxShields(self: *const World, e: *const Entity) f32 {
    const t = e.object_type orelse return 0;
    if (e.max_shields > 0) return e.max_shields;
    return t.max_health * self.teamUpgrades(e.team).max_shields;
}

/// CraftClass::GetScanRange: `rangeScan` x the team's sensor upgrade.
pub fn scanRange(self: *const World, e: *const Entity) f32 {
    const t = e.object_type orelse return 0;
    // Craft::DisableSensors (0x4c9610) and mDisableSystem set the scanner
    // to CraftClass's damagedScan (0x4c0c40), with the same upgrade.
    const out = e.disabled(.sensors) or e.nebula & world.NebulaFx.sensors != 0;
    return (if (out) t.damaged_scan else t.range_scan) * self.teamUpgrades(e.team).scan;
}
