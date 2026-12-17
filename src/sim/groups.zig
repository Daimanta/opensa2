//! Formations and fleets. World's methods for this live here; World
//! (world.zig) names each, so they are called as world.method() as before.

const std = @import("std");
const world = @import("world.zig");
const World = world.World;
const formation = @import("formation.zig");
const Entity = world.Entity;
const FormationGroup = world.FormationGroup;
const dt = world.dt;
const form_up_timeout = world.form_up_timeout;
const slot_tolerance = world.slot_tolerance;
const chase = World.chase;
const distance = World.distance;
const fire = World.fire;
const tooFar = World.tooFar;

/// Attacks `target_id` in formation: `ids[0]` leads and fights as
/// usual; the others, attacking the same target, keep their slots
/// (`offsets`, as for orderFormation) around it and fire from there.
pub fn orderFormationAttack(self: *World, all_ids: []const u32, all_offsets: []const [3]f32, target_id: u32) void {
    const t = self.get(target_id) orelse return;
    var g: FormationGroup = .{ .target = t.position, .forward = .{ 0, 1 }, .phase = .travel, .attack = target_id };
    for (all_ids[0..@min(all_ids.len, FormationGroup.max)], 0..) |id, i| {
        self.orderAttack(id, target_id);
        const e = self.get(id) orelse continue;
        if (e.attack != target_id or !e.movement.canMove()) continue;
        g.members[g.n] = id;
        g.offsets[g.n] = all_offsets[i];
        g.n += 1;
    }
    if (g.n < 2) return;
    const lead = self.get(g.members[0]).?;
    const fx = t.position[0] - lead.position[0];
    const fz = t.position[2] - lead.position[2];
    const fl = @sqrt(fx * fx + fz * fz);
    if (fl > 1) g.forward = .{ fx / fl, fz / fl };
    var index: usize = self.groups.items.len;
    for (self.groups.items, 0..) |og, i| if (!og.active) {
        index = i;
        break;
    };
    if (index == self.groups.items.len) self.groups.append(self.gpa, g) catch return else self.groups.items[index] = g;
    for (g.members[0..g.n]) |id| self.get(id).?.group = @intCast(index + 1);
}

/// A follower in a group attacking its own target: kept in its slot by
/// the group, not closing in or manoeuvring by itself, while its
/// weapons reach the target from there. Out of range it closes in on
/// its own and takes its slot again once in range (in the original the
/// commander moves the fleet closer while anyone is out of range,
/// AIFleet::IsAnyoneOutOfRange).
pub fn heldInFormation(self: *const World, e: *const Entity) bool {
    if (e.group == 0 or e.attack == null) return false;
    const g = &self.groups.items[e.group - 1];
    if (!(g.active and g.attack != 0 and g.attack == e.attack.? and g.members[0] != e.id)) return false;
    const t = self.getConst(g.attack) orelse return false;
    return !tooFar(e, t);
}

/// Moves `ids` in formation to `target`: `offsets` are their slots in
/// the formation's frame (x right, y up, z forward; ids[0] leads),
/// facing from the group's centre to the target. At warp the ships go
/// straight to their slots (warp leaves no time to keep formation).
pub fn orderFormation(self: *World, all_ids: []const u32, all_offsets: []const [3]f32, target: [3]f32, warp: bool) void {
    // Ships that refuse orders (priority repair) stay out of it.
    var id_buf: [FormationGroup.max]u32 = undefined;
    var offset_buf: [FormationGroup.max][3]f32 = undefined;
    var n: usize = 0;
    for (all_ids[0..@min(all_ids.len, FormationGroup.max)], 0..) |id, i| if (!self.orderLocked(id)) {
        id_buf[n] = id;
        offset_buf[n] = all_offsets[i];
        n += 1;
    };
    const ids = id_buf[0..n];
    const offsets = offset_buf[0..n];
    if (n == 0) return;
    var centre: [3]f32 = .{ 0, 0, 0 };
    var count: f32 = 0;
    for (ids[0..n]) |id| if (self.get(id)) |e| {
        for (0..3) |k| centre[k] += e.position[k];
        count += 1;
    };
    if (count == 0) return;
    for (&centre) |*c| c.* /= count;
    var fw: [2]f32 = .{ target[0] - centre[0], target[2] - centre[2] };
    const len = @sqrt(fw[0] * fw[0] + fw[1] * fw[1]);
    fw = if (len > 1) .{ fw[0] / len, fw[1] / len } else .{ 0, 1 };
    if (warp or n == 1) {
        for (ids[0..n], 0..) |id, i| {
            const o = formation.rotate(offsets[i], fw);
            self.orderWarpOr(id, .{ target[0] + o[0], target[1] + o[1], target[2] + o[2] }, warp);
        }
        return;
    }
    var g: FormationGroup = .{ .target = target, .forward = fw };
    for (ids[0..n], 0..) |id, i| {
        const e = self.get(id) orelse continue;
        if (!e.alive or !e.movement.canMove()) continue;
        self.order(id, e.position);
        self.clearGoal(e);
        g.members[g.n] = id;
        g.offsets[g.n] = offsets[i];
        g.n += 1;
    }
    if (g.n == 0) return;
    // Reuse a finished group's place.
    var index: usize = self.groups.items.len;
    for (self.groups.items, 0..) |og, i| if (!og.active) {
        index = i;
        break;
    };
    if (index == self.groups.items.len) self.groups.append(self.gpa, g) catch return else self.groups.items[index] = g;
    for (g.members[0..g.n]) |id| {
        const e = self.get(id).?;
        e.group = @intCast(index + 1);
    }
}

pub fn orderWarpOr(self: *World, id: u32, to: [3]f32, warp: bool) void {
    if (warp) self.orderWarp(id, to) else self.order(id, to);
}

/// Takes `e` out of its formation group; the group ends without its
/// leader.
pub fn leaveGroup(self: *World, e: *Entity) void {
    if (e.group == 0) return;
    const g = &self.groups.items[e.group - 1];
    e.group = 0;
    e.speed_cap = 0;
    if (g.n > 0 and g.members[0] == e.id) self.endGroup(g);
}

pub fn endGroup(self: *World, g: *FormationGroup) void {
    g.active = false;
    for (g.members[0..g.n]) |id| if (self.get(id)) |m| if (m.group != 0 and &self.groups.items[m.group - 1] == g) {
        m.group = 0;
        m.speed_cap = 0;
    };
}

/// Slot point of member `i` around the leader, facing the group's way.
pub fn slotPoint(g: *const FormationGroup, leader: [3]f32, i: usize) [3]f32 {
    const o = formation.rotate(g.offsets[i], g.forward);
    const lo = formation.rotate(g.offsets[0], g.forward);
    return .{ leader[0] + o[0] - lo[0], leader[1] + o[1] - lo[1], leader[2] + o[2] - lo[2] };
}

pub fn updateGroups(self: *World) void {
    for (self.groups.items) |*g| {
        if (!g.active) continue;
        const leader = self.get(g.members[0]) orelse {
            self.endGroup(g);
            continue;
        };
        if (!leader.alive or leader.group == 0) {
            self.endGroup(g);
            continue;
        }
        g.timer += dt;
        if (g.attack != 0) {
            // Attacking in formation: over once the leader has another
            // target (or none); the others hold their slots around it,
            // facing the target.
            const t = self.getConst(g.attack);
            if (t == null or !t.?.alive or leader.attack == null or leader.attack.? != g.attack) {
                self.endGroup(g);
                continue;
            }
            const fx = t.?.position[0] - leader.position[0];
            const fz = t.?.position[2] - leader.position[2];
            const fl = @sqrt(fx * fx + fz * fz);
            if (fl > 1) g.forward = .{ fx / fl, fz / fl };
            for (g.members[0..g.n], 0..) |id, i| {
                if (i == 0) continue;
                const m = self.get(id) orelse continue;
                if (!m.alive or m.group == 0 or m.attack == null or m.attack.? != g.attack) continue;
                // Out of range: it closes in by itself (chase).
                if (tooFar(m, t.?)) continue;
                const slot = slotPoint(g, leader.position, i);
                if (distance(m.position, slot) > slot_tolerance / 2) {
                    if (m.goal == null or distance(m.goal.?, slot) > 40) self.setGoal(m, slot);
                } else if (m.goal != null) {
                    self.clearGoal(m);
                    m.speed = 0;
                }
            }
            continue;
        }
        switch (g.phase) {
            .form => {
                // Everyone to their slot around where the leader is.
                var formed = true;
                for (g.members[0..g.n], 0..) |id, i| {
                    const m = self.get(id) orelse continue;
                    if (!m.alive or m.group == 0) continue;
                    const slot = slotPoint(g, leader.position, i);
                    if (distance(m.position, slot) > slot_tolerance) {
                        formed = false;
                        if (m.goal == null or distance(m.goal.?, slot) > slot_tolerance / 2) self.setGoal(m, slot);
                    }
                }
                if (formed or g.timer > form_up_timeout) {
                    g.phase = .travel;
                    g.timer = 0;
                    // The slowest ship sets the pace; followers may go a
                    // little faster to keep their slots.
                    var pace: f32 = std.math.floatMax(f32);
                    for (g.members[0..g.n]) |id| if (self.get(id)) |m| if (m.alive and m.group != 0) {
                        pace = @min(pace, m.movement.max_speed);
                    };
                    for (g.members[0..g.n], 0..) |id, i| if (self.get(id)) |m| if (m.alive and m.group != 0) {
                        m.speed_cap = if (i == 0) pace else pace * 1.2;
                    };
                    const lo = formation.rotate(g.offsets[0], g.forward);
                    self.setGoal(leader, .{ g.target[0] + lo[0], g.target[1] + lo[1], g.target[2] + lo[2] });
                }
            },
            .travel => {
                const arrived = leader.goal == null;
                for (g.members[0..g.n], 0..) |id, i| {
                    if (i == 0) continue;
                    const m = self.get(id) orelse continue;
                    if (!m.alive or m.group == 0) continue;
                    // At the end, the slot around the target; on the
                    // way, the slot around the leader.
                    const slot = if (arrived) slotPoint(g, .{ g.target[0], leader.position[1], g.target[2] }, i) else slotPoint(g, leader.position, i);
                    if (m.goal == null or distance(m.goal.?, slot) > 40) self.setGoal(m, slot);
                }
                if (arrived) self.endGroup(g);
            },
        }
    }
}
