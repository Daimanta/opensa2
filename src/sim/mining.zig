//! Mining: freighters, moons and docks, planet mining stations. World's
//! methods for this live here; World (world.zig) names each, so they are
//! called as world.method() as before.

const std = @import("std");
const world = @import("world.zig");
const World = world.World;
const fmath = @import("fmath.zig");
const types = @import("types.zig");
const economy = @import("economy.zig");
const debrief = @import("debrief.zig");
const Entity = world.Entity;
const Orbit = world.Orbit;
const Resources = world.Resources;
const Topic = world.Topic;
const dt = world.dt;
const orbital_reach = world.orbital_reach;
const DockCtx = World.DockCtx;
const SourceCtx = World.SourceCtx;
const distance = World.distance;
const followSpline = World.followSpline;
const leaveDock = World.leaveDock;
const order = World.order;
const repairLineDir = World.repairLineDir;
const shipRadius = World.shipRadius;
const startSpline = World.startSpline;
const step = World.step;

pub fn nearest(self: *World, from: [3]f32, ctx: anytype, comptime pred: fn (@TypeOf(ctx), *const Entity) bool) ?u32 {
    var best: ?u32 = null;
    var best_d: f32 = std.math.inf(f32);
    for (self.entities.items) |*o| {
        if (!o.alive or !pred(ctx, o)) continue;
        const d = distance(from, o.position);
        if (d < best_d) {
            best = o.id;
            best_d = d;
        }
    }
    return best;
}

/// What a miner would take from `o` (preferring biomatter, then
/// dilithium, latinum, metal), if anything.
pub fn sourceKind(miner: types.Miner, o: *const Entity) ?types.Cargo {
    if (!o.alive) return null;
    const r = (o.object_type orelse return null).resource orelse return null;
    const preference = [_]types.Cargo{ .biomatter, .dilithium, .latinum, .metal };
    for (preference) |k| {
        const i = @backingInt(k);
        if (miner.capacity[i] > 0 and r.amounts[i] > 0 and (r.infinite or o.left[i] > 0)) return k;
    }
    return null;
}

pub fn hasKind(ctx: SourceCtx, o: *const Entity) bool {
    const r = (o.object_type orelse return false).resource orelse return false;
    const i = @backingInt(ctx.kind);
    // Planets are only mined on order.
    if (o.object_type.?.kind == .planet) return false;
    return ctx.miner.capacity[i] > 0 and r.amounts[i] > 0 and (r.infinite or o.left[i] > 0);
}

/// ResourceTransferInterface::GetNearestTransferStation (0x4d71e0): of
/// the team's finished stations that take the cargo, the one with the
/// lowest (centre distance - both radii) / the freighter's top speed
/// + 5 per craft already in its unloading line.
pub fn bestDock(self: *World, e: *const Entity, ctx: DockCtx) ?u32 {
    const speed = @max(e.movement.max_speed, 1);
    var best: ?u32 = null;
    var best_score: f32 = 1e30;
    for (self.entities.items) |*o| {
        if (!o.alive or !isDock(ctx, o)) continue;
        var queued: f32 = 0;
        for (self.entities.items) |*q| {
            if (q.alive and q.id != e.id and q.dock_stage > 0 and World.inLine(q, o.id, false)) queued += 1;
        }
        const gap = distance(e.position, o.position) - World.radiusOf(e) - World.radiusOf(o);
        const score = gap / speed + 5 * queued;
        if (score < best_score) {
            best_score = score;
            best = o.id;
        }
    }
    return best;
}

pub fn isDock(ctx: DockCtx, o: *const Entity) bool {
    return o.team == ctx.team and o.alive and o.complete() and (o.object_type orelse return false).dock_rates[@backingInt(ctx.kind)] > 0;
}

pub fn resourceOf(r: *Resources, k: types.Cargo) *f32 {
    return switch (k) {
        .dilithium => &r.dilithium,
        .latinum => &r.latinum,
        .metal => &r.metal,
        .biomatter => &r.biomatter,
    };
}

/// Steers towards a point `reach` short of `goal`; true once within reach.
/// With `match_height`, the target's height is the goal's (flying into
/// a station); otherwise the entity keeps its own height.
pub fn approach(self: *World, e: *Entity, goal: [3]f32, reach: f32, match_height: bool) bool {
    const d = distance(e.position, goal);
    const height_ok = !match_height or @abs(e.position[1] - goal[1]) < 5;
    if (d <= reach and height_ok) {
        self.clearGoal(e);
        e.speed = 0;
        return true;
    }
    // Aim once for a point inside the reach; keep that path while the
    // destination stays near it.
    if (e.goal) |g| if (distance(g, goal) <= reach) return false;
    const k = if (d > reach) (d - reach * 0.7) / d else 0;
    self.setGoal(e, .{
        e.position[0] + (goal[0] - e.position[0]) * k,
        if (match_height) goal[1] else e.position[1],
        e.position[2] + (goal[2] - e.position[2]) * k,
    });
    return false;
}

/// Orbit radius around a moon: inside the mining reach.
pub fn orbitRadius(miner: types.Miner) f32 {
    return miner.reach * 0.75;
}

/// Circles the moon counter-clockwise (seen from above) at half speed,
/// easing onto the orbit radius.
pub fn orbit(e: *Entity, center: [3]f32, radius: f32) void {
    orbitAt(e, center, radius, 0.5);
}

/// Circles `center` counter-clockwise at `fraction` of full speed,
/// easing onto `radius` (CraftProcess::Circle_Static_Target).
pub fn orbitAt(e: *Entity, center: [3]f32, radius: f32, fraction: f32) void {
    e.target = null;
    e.goal = null;
    const dx = e.position[0] - center[0];
    const dz = e.position[2] - center[2];
    const r = @max(@sqrt(dx * dx + dz * dz), 1);
    const speed = e.movement.max_speed * fraction;
    const angle = fmath.atan2(dx, dz) + speed / @max(radius, 1) * dt;
    const new_r = r + (radius - r) * @min(dt * 0.8, 1);
    e.position[0] = center[0] + fmath.sin(angle) * new_r;
    e.position[2] = center[2] + fmath.cos(angle) * new_r;
    // Tangent of (sin a, cos a) is (cos a, -sin a): heading a + pi/2.
    e.heading = angle + std.math.pi / 2.0;
    while (e.heading > std.math.pi) e.heading -= std.math.tau;
    e.speed = speed;
}

/// Whether `e`'s mining beam is on this tick: one beam every `period`
/// seconds (the weapon's shotDelay) lasting `on` (the ordnance's
/// lifeSpan), mostly on, briefly off; offset per object. Always on
/// without a beam.
pub fn beamOn(e: *const Entity, tick: u64) bool {
    const t = e.object_type orelse return true;
    const mb = t.mine_beam orelse return true;
    if (mb.period <= 0 or mb.on >= mb.period) return true;
    const now = @as(f32, @floatFromInt(tick)) * dt + @as(f32, @floatFromInt(e.id % 7)) * 0.37;
    return @mod(now, mb.period) < mb.on;
}

/// The race's `miningRateModifier`, and for the player the difficulty's
/// mining modifier (MiningBeam::MineResources).
pub fn miningFactor(self: *const World, e: *const Entity) f32 {
    const race: f32 = if (e.team >= 0 and e.team < economy.max_teams) self.race_crew[@intCast(e.team)].mining else 1;
    return race * (if (e.team == 1) self.user_mining else 1);
}

/// ResourceInterface::MineResource (0x4d65f0) for one tick: `rate` x the
/// resource's miningRate x dt, at most `space`, taken from `left`. At or
/// below its trickleAmount the amount left stays put and mining goes
/// on at trickleMiningRateFraction of the rate.
pub fn mineResource(res: types.Resource, left: *f32, rate: f32, space: f32) f32 {
    if (space <= 0) return 0;
    if (res.infinite) return @min(res.mining_rate * rate * dt, space);
    if (left.* <= 0) return 0;
    if (left.* <= res.trickle_amount) {
        left.* = res.trickle_amount;
        return res.mining_rate * res.trickle_fraction * rate * dt;
    }
    const amount = @min(res.mining_rate * rate * dt, space, left.*);
    left.* -= amount;
    return amount;
}

/// ResourceInterface::MineResource (0x4d65f0) marks the resource
/// depleted when a take leaves it empty or below its trickle amount
/// (class +0x18); from then on it only trickles. Only that take says
/// so.
pub fn justDepleted(res: types.Resource, before: f32, after: f32) bool {
    if (before <= 0 or before <= res.trickle_amount) return false;
    return after <= 0 or after < res.trickle_amount;
}

/// The depletion line (MineResource 0x4d6752), about the miner
/// (ResourceInterface::GetMiner) or else the planet's mining station,
/// so to its team: MoonDepleted for dilithium, LatinumNebulaDepleted
/// for latinum, PlanetDepleted for metal; nothing for biomatter.
pub fn sayDepleted(self: *World, kind: types.Cargo, about: *const Entity) void {
    const topic: Topic = switch (kind) {
        .dilithium => .MoonDepleted,
        .latinum => .LatinumNebulaDepleted,
        .metal => .PlanetDepleted,
        else => return,
    };
    self.say(topic, about);
}

/// The freighter really mining `moon`: its `miner` if that one is still
/// at it, else 0.
pub fn activeMiner(self: *const World, moon: *const Entity) u32 {
    if (moon.miner == 0) return 0;
    const c = self.getConst(moon.miner) orelse return 0;
    if (!c.alive or c.mine_state != .mining or c.mine_waiting or c.moon == null or c.moon.? != moon.id) return 0;
    return moon.miner;
}

pub fn updateMining(self: *World, e: *Entity) void {
    // Out of a station's unloading line once it has other things to do.
    if (e.duty != .repair and e.duty != .wormhole and e.mine_state != .to_dock and e.mine_state != .unloading and e.trade_leg == .off) e.dock_stage = 0;
    if (e.mine_state == .off) return;
    const miner = (e.object_type orelse return).miner orelse return;
    switch (e.mine_state) {
        .off => {},
        .to_moon => {
            if (e.moon) |id| if (sourceKind(miner, self.get(id).?) == null) {
                e.moon = null;
            };
            // Keep mining the kind already in the hold; else dilithium.
            if (e.moon == null) {
                const kind: types.Cargo = if (e.cargo > 0) e.cargo_kind else .dilithium;
                e.moon = self.nearest(e.position, SourceCtx{ .miner = miner, .kind = kind }, hasKind);
            }
            const moon = self.get(e.moon orelse {
                e.mine_state = if (e.cargo > 0) .to_dock else .off;
                return;
            }).?;
            const reach = orbitRadius(miner) + (if (moon.object_type.?.kind == .planet) moon.object_type.?.radius else 0);
            if (self.approach(e, moon.position, reach * 1.15, false)) {
                e.mine_state = .mining;
                // Not mining until the next step has checked whether
                // another freighter holds the moon.
                e.mine_waiting = true;
                orbit(e, moon.position, reach);
            }
        },
        .mining => {
            const moon = self.get(e.moon.?).?;
            const res = moon.object_type.?.resource.?;
            const reach = orbitRadius(miner) + (if (moon.object_type.?.kind == .planet) moon.object_type.?.radius else 0);
            // One freighter mines a moon at a time (CraftProcess::
            // DoMining 0x435b60, ResourceInterface::GetMiner): the
            // others circle 15 further out until it is free.
            const holder = self.activeMiner(moon);
            if (holder != 0 and holder != e.id) {
                e.mine_waiting = true;
                orbit(e, moon.position, reach + 15);
                return;
            }
            e.mine_waiting = false;
            moon.miner = e.id;
            orbit(e, moon.position, reach);
            const kind = sourceKind(miner, moon) orelse {
                e.mine_state = if (e.cargo > 0) .to_dock else .to_moon;
                e.moon = null;
                return;
            };
            // Switching resource: unload first.
            if (kind != e.cargo_kind and e.cargo > 0) {
                e.mine_state = .to_dock;
                return;
            }
            e.cargo_kind = kind;
            const k = @backingInt(kind);
            const capacity = miner.capacity[k];
            // Only while the beam is on (MiningBeam::Simulate calls
            // MineResources each frame of a beam's life).
            if (beamOn(e, self.tick)) {
                const before = moon.left[k];
                const amount = mineResource(res, &moon.left[k], self.miningFactor(e), capacity - e.cargo);
                e.cargo = @min(e.cargo + amount, capacity);
                if (!res.infinite and justDepleted(res, before, moon.left[k])) self.sayDepleted(kind, e);
            }
            if (e.cargo >= capacity or (!res.infinite and moon.left[k] <= 0)) {
                e.mine_state = if (e.cargo > 0) .to_dock else .to_moon;
                e.speed = 0;
            }
        },
        .to_dock => {
            const ctx: DockCtx = .{ .team = e.team, .kind = e.cargo_kind };
            if (e.dock) |id| if (!isDock(ctx, self.get(id).?)) {
                e.dock = null;
                e.dock_stage = 0;
            };
            if (e.dock == null) {
                e.dock = bestDock(self, e, ctx);
                e.dock_stage = 0;
            }
            // No suitable dock: wait where we are.
            const dock = self.get(e.dock orelse return).?;
            // The station's MiningQueueManager: near the end of its
            // line, along a curve into place, up the line; unloading
            // at its head (MiningQueueManager::Activate 0x53a8f0).
            const d = self.unloadDock(dock);
            switch (e.dock_stage) {
                0 => {
                    const spot = self.repairQueueSpot(dock, d, e);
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
                    startSpline(e, spot, repairLineDir(dock, d));
                },
                1 => {
                    if (followSpline(e)) e.dock_stage = 2;
                },
                else => if (self.slideInLine(dock, d, e)) {
                    e.mine_state = .unloading;
                    // ResourceTransferInterface::SetDock (0x4d6f20):
                    // the station's animation loops while docked.
                    self.playAnim(dock, .loop);
                },
            }
        },
        .unloading => {
            const dock = self.get(e.dock.?).?;
            if (!isDock(.{ .team = e.team, .kind = e.cargo_kind }, dock)) {
                e.dock = null;
                e.dock_stage = 0;
                e.mine_state = .to_dock;
                return;
            }
            // ResourceTransferInterface::SimDock (0x4d6e60): one
            // freighter at a time, at the head of the line.
            if (e.dock_stage != 2) {
                e.mine_state = .to_dock;
                return;
            }
            const k = @backingInt(e.cargo_kind);
            const dt_ = dock.object_type.?;
            const amount = @min(dt_.dock_rates[k] * dt, e.cargo);
            e.cargo -= amount;
            if (self.teamResources(e.team)) |team| {
                // Transmuters turn everything into biomatter.
                if (dt_.conversion[k] > 0) team.biomatter += amount * dt_.conversion[k] else resourceOf(team, e.cargo_kind).* += amount;
                // ResourceTransferData::TransferResources.
                const stat: debrief.Stat = if (dt_.conversion[k] > 0) .biomatter_gathered else switch (e.cargo_kind) {
                    .dilithium => .dilithium_gathered,
                    .metal => .metal_gathered,
                    .latinum => .latinum_gathered,
                    else => .biomatter_gathered,
                };
                self.log.add(stat, e.team, if (dt_.conversion[k] > 0) amount * dt_.conversion[k] else amount);
            }
            if (e.cargo <= 0) {
                e.cargo = 0;
                // Out through the MiningOutputQueueManager, then back
                // to its moon (mOutputCraft 0x53a550: mine again).
                e.mine_state = .to_moon;
                leaveDock(dock, self.unloadDock(dock), e);
                // Undocking stops it (EnableAnimation(false)).
                dock.anim = .{};
            }
        },
    }
}

pub fn updateOrbitals(self: *World) void {
    for (self.entities.items) |*st| {
        if (!st.alive or !st.complete()) continue;
        const t = st.object_type orelse continue;
        if (t.orbital_multiplier <= 0) continue;
        st.extracting = 0;
        const team = self.teamResources(st.team) orelse continue;
        var best: ?*Entity = null;
        var best_d: f32 = std.math.inf(f32);
        for (self.entities.items) |*p| {
            const pt = p.object_type orelse continue;
            if (pt.kind != .planet or pt.resource == null) continue;
            const d = distance(p.position, st.position);
            if (d <= pt.radius + orbital_reach and d < best_d) {
                best = p;
                best_d = d;
            }
        }
        const planet = best orelse continue;
        const res = planet.object_type.?.resource.?;
        const m = @backingInt(types.Cargo.metal);
        if (res.amounts[m] <= 0) continue;
        st.extracting = planet.id;
        // MineResources for a PlanetMiningBase: the planet's rate x the
        // station's `miningMultiplier` x the race's modifier, while the
        // extraction beam is on.
        if (!beamOn(st, self.tick)) continue;
        const before = planet.left[m];
        const amount = mineResource(res, &planet.left[m], t.orbital_multiplier * self.miningFactor(st), std.math.floatMax(f32));
        if (!res.infinite and justDepleted(res, before, planet.left[m])) self.sayDepleted(.metal, st);
        team.metal += amount;
        self.log.add(.metal_gathered, st.team, amount);
    }
}
