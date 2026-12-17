//! Node animation from SOD transform channels (kind 0).
//!
//! A channel holds `n` 3x4 transform keys spread evenly over `period`
//! seconds, first and last key equal (key i at i * period / (n - 1)); it
//! replaces its node's local transform and loops. An animated mesh's world
//! transform is the chain of local transforms (animated or static) up to
//! the root. Scalar channels (kind 5) are not evaluated yet.
//!
//! How a channel plays depends on its instance (ST3D_Instance +0xc flags,
//! ST3D_AnimationChannel::Evaluate 0x613910): looping, once forward
//! (then holding the last key) or once backward (then holding the first),
//! timed from when the instance was triggered; an instance whose
//! animation is off shows the first key.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sod = @import("../formats/sod.zig");
const math = @import("../math.zig");

pub const Link = struct {
    static: sod.Transform,
    keys: []const [12]f32 = &.{},
    period: f32 = 0,

    pub fn at(self: Link, t: f32) sod.Transform {
        if (self.keys.len < 2 or self.period <= 0) return if (self.keys.len == 1) self.keys[0] else self.static;
        const pos = @mod(t, self.period) / self.period * @as(f32, @floatFromInt(self.keys.len - 1));
        const i: usize = @min(@as(usize, @intFromFloat(pos)), self.keys.len - 2);
        const f = pos - @as(f32, @floatFromInt(i));
        var out: sod.Transform = undefined;
        for (&out, self.keys[i], self.keys[i + 1]) |*o, a, b| o.* = a + (b - a) * f;
        return out;
    }
};

pub const Mode = enum(u8) { first, loop, once, back };

/// How an instance plays its channels: `mode` since `elapsed` seconds.
pub const Play = struct {
    mode: Mode = .loop,
    elapsed: f32 = 0,

    /// The channel time for a channel of `period` seconds, or null for
    /// its last key (once forward, finished).
    fn time(self: Play, period: f32) ?f32 {
        const e = @max(self.elapsed, 0);
        switch (self.mode) {
            .first => return 0,
            .loop => return @mod(e, period),
            .once => return if (e < period) e else null,
            .back => return if (e < period) period - e else 0,
        }
    }
};

pub fn atPlay(link: Link, play: Play) sod.Transform {
    if (link.keys.len < 2 or link.period <= 0) return link.at(0);
    const t = play.time(link.period) orelse return link.keys[link.keys.len - 1];
    // Exactly the period is the last key, not the first again.
    if (t >= link.period) return link.keys[link.keys.len - 1];
    return link.at(t);
}

/// One animated node: its transform chain, node first, root last.
pub const Chain = struct {
    links: []const Link,

    /// Model-space transform at time `t`, as a right-handed 4x4 (vertices
    /// stored in mirrored node-local space).
    pub fn matrix(self: Chain, t: f32) math.Mat4 {
        var m = self.links[0].at(t);
        for (self.links[1..]) |l| m = sod.composeTransforms(m, l.at(t));
        return math.fromStorm3D(m);
    }

    /// As `matrix`, played by an instance.
    pub fn matrixPlay(self: Chain, play: Play) math.Mat4 {
        var m = atPlay(self.links[0], play);
        for (self.links[1..]) |l| m = sod.composeTransforms(m, atPlay(l, play));
        return math.fromStorm3D(m);
    }
};

pub fn findChannel(file: *const sod.Sod, node_name: []const u8) ?*const sod.Channel {
    for (file.channels) |*c| {
        if (c.keys == .transform and std.ascii.eqlIgnoreCase(c.node, node_name)) return c;
    }
    return null;
}

/// True if `node` or an ancestor has a transform channel.
pub fn isAnimated(file: *const sod.Sod, node: *const sod.Node) bool {
    var current = node;
    var depth: usize = 0;
    while (depth < 64) : (depth += 1) {
        if (findChannel(file, current.name) != null) return true;
        current = file.parentOf(current) orelse return false;
    }
    return false;
}

/// Builds the chain for `node`; keys are copied into `arena`.
pub fn buildChain(arena: Allocator, file: *const sod.Sod, node: *const sod.Node) Allocator.Error!Chain {
    var links: std.ArrayList(Link) = .empty;
    var current: ?*const sod.Node = node;
    var depth: usize = 0;
    while (current) |n| : (depth += 1) {
        if (depth == 64) break;
        var link: Link = .{ .static = n.transform };
        if (findChannel(file, n.name)) |c| {
            link.keys = try arena.dupe([12]f32, c.keys.transform);
            link.period = c.period;
        }
        try links.append(arena, link);
        current = file.parentOf(n);
    }
    return .{ .links = links.items };
}

test "link interpolation and looping" {
    const k0: [12]f32 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0 };
    var k1 = k0;
    k1[9] = 10;
    const link: Link = .{ .static = k0, .keys = &.{ k0, k1, k0 }, .period = 2 };
    try std.testing.expectEqual(@as(f32, 5), link.at(0.5)[9]);
    try std.testing.expectEqual(@as(f32, 10), link.at(1.0)[9]);
    try std.testing.expectEqual(@as(f32, 5), link.at(2.5)[9]); // loops
}

test "instance play modes" {
    const k0: [12]f32 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0 };
    const k1: [12]f32 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 10, 0, 0 };
    const link: Link = .{ .static = k0, .keys = &.{ k0, k1 }, .period = 2 };
    try std.testing.expectEqual(@as(f32, 0), atPlay(link, .{ .mode = .first, .elapsed = 1 })[9]);
    try std.testing.expectEqual(@as(f32, 5), atPlay(link, .{ .mode = .once, .elapsed = 1 })[9]);
    try std.testing.expectEqual(@as(f32, 10), atPlay(link, .{ .mode = .once, .elapsed = 7 })[9]);
    try std.testing.expectEqual(@as(f32, 7.5), atPlay(link, .{ .mode = .back, .elapsed = 0.5 })[9]);
    try std.testing.expectEqual(@as(f32, 0), atPlay(link, .{ .mode = .back, .elapsed = 7 })[9]);
    try std.testing.expectEqual(@as(f32, 5), atPlay(link, .{ .mode = .loop, .elapsed = 5 })[9]);
}
