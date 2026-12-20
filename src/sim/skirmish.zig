//! Skirmish setup: players with a race and a side (chosen before the
//! match), placed on a multiplayer map at its `Camera_N` start points with
//! their race's starting units (`minimalUnitsN` / `standardUnitsN` /
//! `superUnitsN` in the race ODF, e.g. other/fed.odf) and resources.

const std = @import("std");
const fmath = @import("fmath.zig");
const Allocator = std.mem.Allocator;
const odf = @import("../formats/odf.zig");
const bzn = @import("../formats/bzn.zig");
const cfg = @import("../formats/cfg.zig");
const world_mod = @import("world.zig");
const World = world_mod.World;
const types = @import("types.zig");
const economy = @import("economy.zig");
const ai = @import("ai.zig");

pub const UnitSet = enum { minimal, standard, super };

pub const Player = struct {
    /// "federation", "klingon", "romulan", "borg", "cardassian",
    /// "species8472".
    race: []const u8,
    /// Players on the same side are allies.
    side: u8,
    /// TeamColor index chosen in the setup (0: the map's or default).
    colour: u8 = 0,
    /// Start location (the map's Camera_N); 0: the player's number.
    start: u8 = 0,
    /// The name in the setup (GameSetup::getPlayerName): the player's, or
    /// the computer slot's label.
    name: []const u8 = "",
    /// A computer player's difficulty, as the game's slot types: 3 easy,
    /// 4 medium, 5 hard.
    difficulty: u8 = 4,
    /// The original's computer player or ours.
    style: ai.Style = .original,
};

pub const ResourceMode = enum(u8) { normal, lots, unlimited };

/// RTS_CFG.h's <EASY|MEDIUM|HARD>_AI_COST_HANDICAP and _SPEED_HANDICAP:
/// GameObjectClass::Get_*_Cost (0x4cddc0) and Get_Build_Time (0x4ce290)
/// multiply a computer team's costs and build times by its difficulty's
/// (Team +0x248: 3 easy, 4 medium, 5 and 6 hard), on top of the AI Resource
/// Cost and AI Build Time sliders. The defaults are RTS_CFG.h's (the
/// game's compiled ones are 1.2, 0.75 and 0.5 for both).
pub const AiHandicap = struct {
    cost: [3]f32 = .{ 1.2, 0.85, 0.6 },
    speed: [3]f32 = .{ 1.1, 1.0, 0.7 },

    pub fn fromConfig(config: *const cfg.Config) AiHandicap {
        var h: AiHandicap = .{};
        const names = [3][]const u8{ "EASY", "MEDIUM", "HARD" };
        var buf: [40]u8 = undefined;
        for (names, 0..) |n, i| {
            if (config.getFloat(std.fmt.bufPrint(&buf, "{s}_AI_COST_HANDICAP", .{n}) catch continue)) |v| h.cost[i] = @floatCast(v);
            if (config.getFloat(std.fmt.bufPrint(&buf, "{s}_AI_SPEED_HANDICAP", .{n}) catch continue)) |v| h.speed[i] = @floatCast(v);
        }
        return h;
    }

    /// Sets `team`'s cost and build factors for a computer player.
    pub fn apply(h: AiHandicap, world: *World, team: usize, difficulty: u8, ai_cost: f32, ai_build: f32) void {
        const i: ?usize = switch (difficulty) {
            3 => 0,
            4 => 1,
            5, 6 => 2,
            else => null,
        };
        world.cost_factor[team] = ai_cost * (if (i) |k| h.cost[k] else 1);
        world.build_factor[team] = ai_build * (if (i) |k| h.speed[k] else 1);
    }
};

pub const Setup = struct {
    players: []const Player,
    /// sr_normal, sr_lots, sr_unlimited: the race ODF's normal* or lots*
    /// amounts, or `max` for good.
    resource_mode: ResourceMode = .normal,
    max: economy.Resources = .{},
    /// The AI Resource Cost and AI Build Time sliders (0..20, × 0.1).
    ai_cost: f32 = 1,
    ai_build: f32 = 1,
    /// The difficulty handicaps from RTS_CFG.h.
    handicap: AiHandicap = .{},
    warp: bool = true,
    shroud: bool = true,
    fog: bool = true,
    /// The Advanced window's game options (see World): Weapon Strength,
    /// Ship Build Time and Global Build Cost (slider × 0.05).
    damage: f32 = 1,
    ship_build_time: f32 = 1,
    unit_cost: f32 = 1,
    /// Officer Limit: the chosen MP_OFFICER_LIMIT entry's limit (RTS_CFG);
    /// a team's is this × its race's `maxOfficerMultiplier`
    /// (Team::GetMaxOfficers). Null: the starting resources' officers.
    officer_limit: ?f32 = null,
    /// Tech level 0..5 (the frontend loads techlvl.odf's techfile<N>).
    tech_level: u8 = 0,
    /// Cease fire, seconds (GameSetup::getPeaceTime; 0 none).
    peace: f32 = 0,
    ferengi: bool = true,
    /// Infinite Moons/Planets (isInfiniteResources): nothing runs out.
    infinite_resources: bool = false,
    auto_special: bool = true,
    mothers_move: bool = true,
    /// Map depth (GameSetup::GetMapDepth): 0 shallow, 1 normal, 2 deep
    /// space; the frontend sets the map's height bounds from it.
    depth: u8 = 1,
    /// Trade: instant lets allies give each other resources from the comm
    /// panel (convoy does not).
    instant_trade: bool = false,
    /// Give Units: allies can give each other crafts.
    give_units: bool = true,
    /// Slower Physics: the frontend reads types with their trek physics
    /// (types.LoadOptions).
    trek_physics: bool = false,
    /// Players 2.. are computer players (player 1 is the human).
    ai: bool = true,
    units: UnitSet = .standard,
    resources: economy.Resources = economy.default_starting,
};

/// Race ODFs by race name (the ODF's `name`).
const race_odfs = [_]struct { []const u8, []const u8 }{
    .{ "federation", "fed" },  .{ "klingon", "kling" },
    .{ "romulan", "rom" },     .{ "borg", "borg" },
    .{ "cardassian", "card" }, .{ "species8472", "species8472" },
};

pub fn raceOdf(race: []const u8) ?[]const u8 {
    for (race_odfs) |r| if (std.ascii.eqlIgnoreCase(r[0], race)) return r[1];
    return null;
}

/// Parses "federation:1,klingon:2" (side defaults to the player number).
pub fn parsePlayers(arena: Allocator, text: []const u8) ![]Player {
    var out: std.ArrayList(Player) = .empty;
    var it = std.mem.splitScalar(u8, text, ',');
    // race[:side[:easy|medium|hard[:original|opensa2]]]
    while (it.next()) |item| {
        if (item.len == 0) continue;
        var parts = std.mem.splitScalar(u8, item, ':');
        const race = parts.first();
        if (raceOdf(race) == null) return error.UnknownRace;
        var p: Player = .{ .race = race, .side = @intCast(out.items.len + 1) };
        if (parts.next()) |s| p.side = try std.fmt.parseInt(u8, s, 10);
        if (parts.next()) |d| p.difficulty = if (std.mem.eql(u8, d, "easy")) 3 else if (std.mem.eql(u8, d, "medium")) 4 else if (std.mem.eql(u8, d, "hard")) 5 else return error.UnknownDifficulty;
        if (parts.next()) |s| p.style = std.meta.stringToEnum(ai.Style, s) orelse return error.UnknownStyle;
        try out.append(arena, p);
    }
    if (out.items.len == 0 or out.items.len >= economy.max_teams) return error.BadPlayerCount;
    return out.items;
}

/// The race's starting units, ODF names without ".odf".
pub fn startingUnits(arena: Allocator, db: *odf.Database, race: []const u8, set: UnitSet) ![]const []const u8 {
    var obj = try db.resolve(arena, raceOdf(race) orelse return error.UnknownRace);
    defer odf.deinitObject(&obj, arena);
    var out: std.ArrayList([]const u8) = .empty;
    var buf: [32]u8 = undefined;
    for (1..16) |i| {
        const key = std.fmt.bufPrint(&buf, "{t}Units{d}", .{ set, i }) catch break;
        const name = obj.getString(key) orelse continue;
        try out.append(arena, if (std.ascii.endsWithIgnoreCase(name, ".odf")) name[0 .. name.len - 4] else name);
    }
    return out.items;
}

/// Start point of player `n` (1-based): the map's `Camera_n` path.
pub fn startPoint(map: *const bzn.Bzn, n: usize) ?[3]f32 {
    var buf: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "Camera_{d}", .{n}) catch return null;
    const p = map.findPath(name) orelse return null;
    if (p.points.len == 0) return null;
    return p.points[0];
}

/// Loads the map's objects, then adds the players (teams 1..n) with their
/// starting units, sides and resources. Starting units are placed on a
/// spiral round the start point, unrotated (SetupDefaultUnits).
pub fn start(world: *World, table: *types.Table, db: *odf.Database, map: *const bzn.Bzn, setup: Setup) !void {
    try world_mod.loadMap(world, table, map);
    var sides: [economy.max_teams]u8 = @splat(0);
    for (&world.active, 0..) |*a, i| a.* = i >= 1 and i <= setup.players.len;
    for (setup.players, 1..) |p, i| sides[i] = p.side;
    // Unused teams get a side of their own.
    for (setup.players.len + 1..economy.max_teams) |i| sides[i] = @intCast(100 + i);
    world.setAlliances(&sides);
    world.teams = @splat(.{});
    world.table = table;
    if (setup.ai) for (2..setup.players.len + 1) |i| {
        const p = setup.players[i - 1];
        world.ai[i] = .{ .difficulty = p.difficulty, .race = ai.raceIndex(p.race), .style = p.style };
        setup.handicap.apply(world, i, p.difficulty, setup.ai_cost, setup.ai_build);
    };
    for (setup.players, 1..) |p, i| {
        world.race_crew[i] = economy.raceCrew(world.gpa, db, raceOdf(p.race).?);
        world.crew_rate[i] = world.race_crew[i].rate;
        world.team_race[i] = world_mod.raceIndex(p.race);
    }
    world.allow_give = setup.give_units;
    world.instant_trade = setup.instant_trade;
    world.allow_warp = setup.warp;
    world.fog = setup.fog;
    world.to_the_death = true;
    world.damage_scale = setup.damage;
    world.ship_build_scale = setup.ship_build_time;
    world.unit_cost_scale = setup.unit_cost;
    world.tech_level = setup.tech_level;
    world.ferengi.allowed = setup.ferengi;
    world.auto_special = setup.auto_special;
    world.mothers_move = setup.mothers_move;
    // CeaseFireMonitor: over at once without a cease fire.
    world.cease_fire_until = setup.peace;
    world.cease_fire_over = setup.peace <= 0;
    world.cease_fire_warned = false;
    // ResourceInterface::MineResource: with the option, no moon or
    // planet runs out (all of them are on the map by now).
    if (setup.infinite_resources) {
        var it = table.map.valueIterator();
        while (it.next()) |t| if (t.*.resource) |*r| {
            r.infinite = true;
        };
    }
    for (setup.players, 1..) |p, i| {
        const race = raceOdf(p.race).?;
        world.teams[i] = switch (setup.resource_mode) {
            .normal => economy.raceStartingSet(world.gpa, db, race, "normal", setup.resources),
            .lots => economy.raceStartingSet(world.gpa, db, race, "lots", setup.resources),
            .unlimited => blk: {
                world.unlimited[i] = true;
                var r = setup.max;
                r.officers = setup.resources.officers;
                world.unlimited_amounts = r;
                break :blk r;
            },
        };
        // Team::PreLoadAll and GetMaxOfficers: the Officer Limit setting
        // times the race's multiplier.
        world.officer_base[i] = (setup.officer_limit orelse world.officer_base[i]) * world.race_crew[i].max_officer_multiplier;
    }
    world.updateOfficers();

    var points: [economy.max_teams][3]f32 = undefined;
    var center: [3]f32 = .{ 0, 0, 0 };
    for (setup.players, 1..) |p, i| {
        const n: usize = if (p.start > 0) p.start else i;
        const angle = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(setup.players.len)) * std.math.tau;
        points[i] = startPoint(map, n) orelse .{ 3000 + fmath.sin(angle) * 2500, 0, 3000 + fmath.cos(angle) * 2500 };
        for (0..3) |k| center[k] += points[i][k] / @as(f32, @floatFromInt(setup.players.len));
    }

    var arena_state = std.heap.ArenaAllocator.init(world.gpa);
    defer arena_state.deinit();
    for (setup.players, 1..) |p, i| {
        const units = try startingUnits(arena_state.allocator(), db, p.race, setup.units);
        // SetupDefaultUnits (0x488ab0): unrotated, each unit on a spiral
        // round the start point (Team::GetStartLocation, Camera_<n>): at
        // k = 1, 1 + 1/12, ... the point 250 k out at angle 2 pi k, the
        // first where the class may be placed (CanPlaceHere); past k = 40
        // the start point itself.
        const at = points[i];
        var k: f32 = 1;
        for (units) |u| {
            const t = try table.get(u);
            if (t.missing) continue;
            var pos = at;
            while (k <= 40) {
                const a = std.math.tau * k;
                const cand: [3]f32 = .{ at[0] + fmath.sin(a) * 250 * k, at[1], at[2] + fmath.cos(a) * 250 * k };
                k += 1.0 / 12.0;
                if (try placeable(world, t, cand)) {
                    pos = cand;
                    break;
                }
            }
            // Owned strings: table entries live as long as the table.
            _ = try world.spawn(world_mod.makeEntity(t, @intCast(i), pos, 0, "start"));
        }
    }
}

/// CraftClass::CanPlaceHere: a clear footprint (World.canPlace) when the
/// map has bounds; anywhere without.
fn placeable(world: *World, t: *const types.ObjectType, p: [3]f32) !bool {
    var grid = (try world.placementGrid(world.gpa)) orelse return true;
    defer grid.deinit();
    return world.canPlace(&grid, t, p, 0);
}

const testing = std.testing;

test "parse players" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ps = try parsePlayers(arena.allocator(), "federation:1,klingon:2,borg:2");
    try testing.expectEqual(@as(usize, 3), ps.len);
    try testing.expectEqualStrings("klingon", ps[1].race);
    try testing.expectEqual(@as(u8, 2), ps[2].side);
    const solo = try parsePlayers(arena.allocator(), "romulan,cardassian");
    try testing.expectEqual(@as(u8, 2), solo[1].side);
    try testing.expectError(error.UnknownRace, parsePlayers(arena.allocator(), "vulcan"));
    const set = try parsePlayers(arena.allocator(), "borg:1:hard:opensa2,klingon:2:easy");
    try testing.expectEqual(@as(u8, 5), set[0].difficulty);
    try testing.expectEqual(ai.Style.opensa2, set[0].style);
    try testing.expectEqual(@as(u8, 3), set[1].difficulty);
    try testing.expectEqual(ai.Style.original, set[1].style);
}

test "skirmish start: units, sides, resources" {
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    try db.add("fed.odf", "other", "name = \"federation\"\nstandardUnits1 = \"xconst.odf\"\nstandardUnits2 = \"xbase.odf\"\n");
    try db.add("kling.odf", "other", "name = \"klingon\"\nstandardUnits1 = \"xconst.odf\"\n");
    try db.add("phys.odf", "other", "impulseSpeed = 50\n");
    try db.add("xconst.odf", "ships", "ship = 1\nphysicsFile = \"phys.odf\"\nmaxHealth = 150\n");
    try db.add("xbase.odf", "stations", "classLabel = \"starbase\"\nmaxHealth = 6000\n");
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const map: bzn.Bzn = .{ .version = 0, .values = &.{}, .header = &.{}, .objects = &.{}, .mission_class = "", .map_name = "", .paths = &.{} };
    const players = [_]Player{ .{ .race = "federation", .side = 1 }, .{ .race = "klingon", .side = 1 }, .{ .race = "klingon", .side = 2 } };
    try start(&w, &table, &db, &map, .{ .players = &players, .resources = .{ .dilithium = 10 } });
    try testing.expectEqual(@as(usize, 4), w.entities.items.len);
    try testing.expect(w.allied[1][2] and !w.allied[1][3]);
    try testing.expect(w.active[3] and !w.active[4]);
    try testing.expectEqual(@as(f32, 10), w.teams[2].dilithium);
    try testing.expectEqual(@as(f32, 0), w.teams[5].dilithium);
    // On the spiral, unrotated: the starbase 250 out (k = 1, angle 0),
    // the ship 250 x 13/12 out at 30 degrees, about 136 from it.
    try testing.expectEqual(@as(f32, 0), w.entities.items[0].heading);
    const d = World.distance(w.entities.items[0].position, w.entities.items[1].position);
    try testing.expect(d > 120 and d < 150);
}

test "skirmish options: lots, unlimited resources, no warp, no fog" {
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    try db.add("fed.odf", "other", "name = \"federation\"\nnormalDilithium = 100\nlotsDilithium = 3000\nstandardUnits1 = \"xbase.odf\"\n");
    try db.add("kling.odf", "other", "name = \"klingon\"\nstandardUnits1 = \"xbase.odf\"\n");
    try db.add("xbase.odf", "stations", "classLabel = \"starbase\"\nmaxHealth = 6000\nrangeScan = 10\n");
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    const map: bzn.Bzn = .{ .version = 0, .values = &.{}, .header = &.{}, .objects = &.{}, .mission_class = "", .map_name = "", .paths = &.{} };
    const players = [_]Player{ .{ .race = "federation", .side = 1 }, .{ .race = "klingon", .side = 2 } };

    var lots = World.init(testing.allocator, 1);
    defer lots.deinit();
    try start(&lots, &table, &db, &map, .{ .players = &players, .resource_mode = .lots, .warp = false, .fog = false });
    try testing.expectEqual(@as(f32, 3000), lots.teams[1].dilithium);
    try testing.expect(!lots.allow_warp);
    lots.step();
    // Without fog the far enemy starbase is seen.
    try testing.expect(lots.entities.items[1].seenBy(1));

    var unl = World.init(testing.allocator, 1);
    defer unl.deinit();
    try start(&unl, &table, &db, &map, .{ .players = &players, .resource_mode = .unlimited, .max = .{ .dilithium = 999 } });
    unl.teams[1].dilithium -= 500;
    unl.step();
    try testing.expectEqual(@as(f32, 999), unl.teams[1].dilithium);
    try testing.expect(!unl.entities.items[1].seenBy(1));
}

test "skirmish: computer players' costs and build times follow their difficulty" {
    var config: cfg.Config = .{};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try cfg.parse(arena.allocator(), &config, "RTS_CFG.h", "float HARD_AI_COST_HANDICAP = 0.6;\nfloat HARD_AI_SPEED_HANDICAP = 0.7;\nfloat EASY_AI_COST_HANDICAP = 1.3;\n", null);
    const h = AiHandicap.fromConfig(&config);
    var w = World.init(std.testing.allocator, 1);
    defer w.deinit();
    h.apply(&w, 2, 5, 1, 1);
    h.apply(&w, 3, 3, 0.5, 2);
    h.apply(&w, 4, 4, 1, 1);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), w.cost_factor[2], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), w.build_factor[2], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.65), w.cost_factor[3], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2.2), w.build_factor[3], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.85), w.cost_factor[4], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), w.build_factor[4], 1e-6);
}
