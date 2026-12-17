//! The Admiral's Log report and the technology tree text for the host's screens.

const std = @import("std");
const Allocator = std.mem.Allocator;
const armada = @import("armada");
const sim = armada.sim;
const state = &@import("state.zig").state;
const link = &@import("link.zig").link;

/// A team in the Admiral's Log.
pub const ReportPlayer = struct {
    team: i32,
    /// The player's name, else the slot's display name, else "".
    name: []const u8,
    race: []const u8,
    /// The team's minimap colour (GetPlayerColor: Team+0x14).
    colour: [3]f32,
    /// Seen from the player (GetTeamStatusString): nothing for the player.
    relation: enum { self, ally, neutral, enemy },
};

/// What the Admiral's Log shows after a mission: the statistics and the
/// teams that take part (DebriefingData: the game's players and the map's
/// computer slots; team 1 is the player). Strings are copied to `arena`.
pub const Report = struct {
    log: sim.debrief.Log,
    players: []const ReportPlayer,
    /// The map's starting stardate (else cfgINITIAL_STARDATE applies).
    stardate: ?f32,
    /// Ticks played (sim.dt each).
    ticks: u64,
};

pub fn report(arena: Allocator) ?Report {
    const m = &(state.map orelse return null);
    var list: std.ArrayList(ReportPlayer) = .empty;
    // A skirmish's players are the ones set up for it, not the map's slots.
    if (state.skirmish) |sk| for (sk.players, 1..) |p, i| {
        if (i >= sim.economy.max_teams) break;
        list.append(arena, .{
            .team = @intCast(i),
            .name = arena.dupe(u8, if (i == 1) link.player_name else "") catch "",
            .race = arena.dupe(u8, p.race) catch "",
            .colour = m.team_map_rgb[i],
            .relation = if (i == 1) .self else if (m.world.allied[1][i] and m.world.allied[i][1]) .ally else .enemy,
        }) catch return null;
    };
    if (state.skirmish == null) for (m.slots, 0..) |slot, i| {
        if (i == 0 or i >= sim.economy.max_teams) continue;
        if (std.mem.eql(u8, slot.kind, "empty")) continue;
        const team: i32 = @intCast(i);
        const name = if (i == 1) link.player_name else slot.name;
        list.append(arena, .{
            .team = team,
            .name = arena.dupe(u8, name) catch "",
            .race = arena.dupe(u8, if (slot.race.len > 0) slot.race else m.player_race) catch "",
            .colour = m.team_map_rgb[i],
            .relation = if (i == 1) .self else if (m.world.allied[1][i] and m.world.allied[i][1]) .ally else if (m.world.neutral[1][i] or m.world.neutral[i][1]) .neutral else .enemy,
        }) catch return null;
    };
    var log = m.world.log.clone(arena) catch return null;
    for (log.battles.items) |*b| b.place = arena.dupe(u8, b.place) catch "";
    for (log.records.items) |*r| {
        r.odf = arena.dupe(u8, r.odf) catch "";
        r.unit_name = arena.dupe(u8, r.unit_name) catch "";
        r.name = arena.dupe(u8, r.name) catch "";
    }
    if (link.result) |won| log.winner[1] = won;
    // DebriefingData::SetWinner for every victorious team.
    if (m.world.game_over) for (1..sim.economy.max_teams) |i| {
        if (i < log.winner.len) log.winner[i] = m.world.victors & (@as(u16, 1) << @intCast(i)) != 0;
    };
    return .{ .log = log, .players = list.items, .stardate = m.stardate, .ticks = m.world.tick };
}

/// The Technology Tree window's text for the player (TechnologyTree::
/// ToText), or null without a tech tree. "*" marks what the player cannot
/// build yet: a prerequisite it does not have.
pub fn techTreeText(arena: Allocator) ?[]const u8 {
    const m = &(state.map orelse return null);
    const tree = m.world.tech orelse return null;
    const Have = struct {
        world: *const sim.World,
        pub fn exists(h: @This(), key: []const u8) bool {
            for (h.world.entities.items) |*o| {
                if (o.team != 1 or !o.alive or !o.complete()) continue;
                var name = o.odf;
                if (std.ascii.endsWithIgnoreCase(name, ".odf")) name = name[0 .. name.len - 4];
                if (std.ascii.eqlIgnoreCase(name, key)) return true;
            }
            return false;
        }
    };
    const items = sim.techtext.build(arena, tree, &state.odfs, Have{ .world = &m.world }) catch return null;
    return sim.techtext.toText(arena, items, m.player_race) catch null;
}
