//! Team resources and the economy rules that are not per-object.

const std = @import("std");
const files = @import("../files.zig");
const cfg = @import("../formats/cfg.zig");
const tt = @import("../formats/tt.zig");
const odf = @import("../formats/odf.zig");
const Io = std.Io;

/// A race's `crewAccumulationRate` from its race ODF (e.g. other/fed.odf).
pub fn raceCrewRate(gpa: std.mem.Allocator, db: *odf.Database, race_odf: []const u8) f32 {
    var obj = db.resolve(gpa, race_odf) catch return default_crew_rate;
    defer odf.deinitObject(&obj, gpa);
    return obj.getFloat("crewAccumulationRate") orelse default_crew_rate;
}

/// A race's crew rules (its race ODF, e.g. other/fed.odf).
pub const RaceCrew = struct {
    /// Crew per second per starbase (`crewAccumulationRate`).
    rate: f32 = default_crew_rate,
    /// Crew fractions below which a ship's crew is at yellow and red
    /// status (`crewYellowStatus`, `crewRedStatus`).
    yellow: f32 = 0.4,
    red: f32 = 0.2,
    /// Repair time and weapon delay multipliers at yellow and red crew
    /// status (`repairYellow/Red`, `weaponYellow/Red`).
    repair_yellow: f32 = 1.5,
    repair_red: f32 = 2,
    weapon_yellow: f32 = 1,
    weapon_red: f32 = 2,
    /// Boarding party strength (`boardingStrength`, the game's default 1;
    /// 0: cannot board or be boarded).
    boarding: f32 = 1,
    /// Computer players pull ships back below this crew fraction
    /// (`crewRetreatRatio`, the game's default 0.15).
    retreat: f32 = 0.15,
    /// Computer players pull ships back below this shield fraction
    /// (`retreatStrength`, Race +0x280, the game's default 0.25).
    retreat_shields: f32 = 0.25,
    /// System repair time multiplier (`repairStrength`, Race +0x278,
    /// default 1; Craft::mComputeModifiedRepairTime 0x4c8cf0).
    repair_strength: f32 = 1,
    /// Mining speed multiplier for its freighters and orbital stations
    /// (`miningRateModifier`, default 1; Race +0x488).
    mining: f32 = 1,
    /// Its share of the officer limit (`maxOfficerMultiplier`, default 1;
    /// Race +0x274, Team::GetMaxOfficers).
    max_officer_multiplier: f32 = 1,
    /// Its cargo ships and trading stations may trade, and its trading
    /// stations buy resources (`canTrade`, default 1; Race +0x491; the
    /// Borg have 0).
    can_trade: bool = true,
    /// Transporters (Craft::CanStartTransportingTo 0x4c7bb0): its crafts
    /// may beam to another team's (`canCommandeer`, Race +0x48f) and may
    /// be beamed to at all (`canBeCommandeered`, +0x490). Defaults 1;
    /// Species 8472 has both 0.
    can_commandeer: bool = true,
    can_be_commandeered: bool = true,
    /// The sparkle its crafts' transporters put on both ends of a
    /// transport (`transportSprite`, Race +0x254, default "ftransport";
    /// Craft::StartTransport 0x4c7a90).
    transport_sprite_buf: [32]u8 = default_transport_sprite,
    transport_sprite_len: u8 = "ftransport".len,

    pub fn transportSprite(self: *const RaceCrew) []const u8 {
        return self.transport_sprite_buf[0..self.transport_sprite_len];
    }
};

const default_transport_sprite: [32]u8 = blk: {
    var b: [32]u8 = @splat(0);
    @memcpy(b[0.."ftransport".len], "ftransport");
    break :blk b;
};

pub fn raceCrew(gpa: std.mem.Allocator, db: *odf.Database, race_odf: []const u8) RaceCrew {
    var obj = db.resolve(gpa, race_odf) catch return .{};
    defer odf.deinitObject(&obj, gpa);
    var c: RaceCrew = .{};
    c.rate = obj.getFloat("crewAccumulationRate") orelse c.rate;
    c.max_officer_multiplier = obj.getFloat("maxOfficerMultiplier") orelse c.max_officer_multiplier;
    c.yellow = obj.getFloat("crewYellowStatus") orelse c.yellow;
    c.red = obj.getFloat("crewRedStatus") orelse c.red;
    c.repair_yellow = obj.getFloat("repairYellow") orelse c.repair_yellow;
    c.repair_red = obj.getFloat("repairRed") orelse c.repair_red;
    c.weapon_yellow = obj.getFloat("weaponYellow") orelse c.weapon_yellow;
    c.weapon_red = obj.getFloat("weaponRed") orelse c.weapon_red;
    c.boarding = obj.getFloat("boardingStrength") orelse c.boarding;
    c.retreat = obj.getFloat("crewRetreatRatio") orelse c.retreat;
    c.retreat_shields = obj.getFloat("retreatStrength") orelse c.retreat_shields;
    c.repair_strength = obj.getFloat("repairStrength") orelse c.repair_strength;
    c.mining = obj.getFloat("miningRateModifier") orelse c.mining;
    c.can_trade = obj.getBool("canTrade") orelse c.can_trade;
    c.can_commandeer = obj.getBool("canCommandeer") orelse c.can_commandeer;
    c.can_be_commandeered = obj.getBool("canBeCommandeered") orelse c.can_be_commandeered;
    if (obj.getString("transportSprite")) |s| if (s.len > 0 and s.len <= c.transport_sprite_buf.len) {
        @memcpy(c.transport_sprite_buf[0..s.len], s);
        c.transport_sprite_len = @intCast(s.len);
    };
    return c;
}

/// A race's starting resources: its race ODF's `normalDilithium`,
/// `normalMetal`, `normalLatinum` and `normalCrew` (the "normal" starting
/// resources setting; RTS_CFG.h says they moved there), else `fallback`'s.
pub fn raceStarting(gpa: std.mem.Allocator, db: *odf.Database, race_odf: []const u8, fallback: Resources) Resources {
    return raceStartingSet(gpa, db, race_odf, "normal", fallback);
}

/// The race's `<set>Dilithium` etc.: "normal" or "lots", the instant
/// action Resources settings (Race::GetStartingResource 0x48c290).
pub fn raceStartingSet(gpa: std.mem.Allocator, db: *odf.Database, race_odf: []const u8, set: []const u8, fallback: Resources) Resources {
    var obj = db.resolve(gpa, race_odf) catch return fallback;
    defer odf.deinitObject(&obj, gpa);
    var r = fallback;
    var buf: [32]u8 = undefined;
    const keys = [_][]const u8{ "Dilithium", "Metal", "Latinum", "Crew", "Biomatter" };
    for (keys, 0..) |k, i| {
        const key = std.fmt.bufPrint(&buf, "{s}{s}", .{ set, k }) catch continue;
        const v: f32 = @floatCast(obj.getFloat(key) orelse continue);
        switch (i) {
            0 => r.dilithium = v,
            1 => r.metal = v,
            2 => r.latinum = v,
            3 => r.crew = v,
            else => r.biomatter = v,
        }
    }
    return r;
}

/// RTS_CFG.h's MAX_DILITHIUM etc. (Team::s_cfgMAX_*): the unlimited
/// starting resources, which then never change (Team::Add* and Set* do
/// nothing for such a team).
pub fn maxFromConfig(config: *const cfg.Config) Resources {
    var r: Resources = .{ .dilithium = 999999, .metal = 999999, .latinum = 99999, .crew = 99999, .biomatter = 9999999 };
    if (config.getFloat("MAX_DILITHIUM")) |v| r.dilithium = @floatCast(v);
    if (config.getFloat("MAX_METAL")) |v| r.metal = @floatCast(v);
    if (config.getFloat("MAX_LATINUM")) |v| r.latinum = @floatCast(v);
    if (config.getFloat("MAX_CREW")) |v| r.crew = @floatCast(v);
    if (config.getFloat("MAX_BIOMATTER")) |v| r.biomatter = @floatCast(v);
    return r;
}

/// Loads `techtree/<name>` (with its includes) from the install's techtree
/// folder. Null when the file does not exist.
pub fn loadTechTree(arena: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8) !?*tt.TechTree {
    const Ctx = struct {
        arena: std.mem.Allocator,
        io: Io,
        dir: Io.Dir,
        fn read(ptr: *anyopaque, file: []const u8) ?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return files.read(self.io, self.dir, self.arena, file, .limited(4 * 1024 * 1024)) catch null;
        }
    };
    const src = files.read(io, dir, arena, name, .limited(4 * 1024 * 1024)) catch return null;
    const ctx = try arena.create(Ctx);
    ctx.* = .{ .arena = arena, .io = io, .dir = dir };
    const tree = try arena.create(tt.TechTree);
    tree.* = .{};
    try tt.parse(arena, tree, name, src, .{ .context = ctx, .read = Ctx.read });
    return tree;
}

pub const max_teams = 9;

/// Race ODF `crewAccumulationRate` when unknown.
pub const default_crew_rate: f32 = 4;
/// RTS_CFG.h STARTING_CREW_CAPACITY: crew capacity without stations.
pub const default_crew_capacity: f32 = 250;

pub const Resources = struct {
    dilithium: f32 = 0,
    metal: f32 = 0,
    latinum: f32 = 0,
    biomatter: f32 = 0,
    crew: f32 = 0,
    officers: f32 = 0,

    pub fn covers(self: Resources, cost: Resources) bool {
        return self.dilithium >= cost.dilithium and self.metal >= cost.metal and
            self.latinum >= cost.latinum and self.biomatter >= cost.biomatter and
            self.crew >= cost.crew and self.officers >= cost.officers;
    }

    pub fn sub(self: *Resources, cost: Resources) void {
        self.dilithium -= cost.dilithium;
        self.metal -= cost.metal;
        self.latinum -= cost.latinum;
        self.biomatter -= cost.biomatter;
        self.crew -= cost.crew;
        self.officers -= cost.officers;
    }

    pub fn add(self: *Resources, gain: Resources) void {
        self.dilithium += gain.dilithium;
        self.metal += gain.metal;
        self.latinum += gain.latinum;
        self.biomatter += gain.biomatter;
        self.crew += gain.crew;
        self.officers += gain.officers;
    }
};

/// Starting resources. RTS_CFG.h's STARTING_* values are what the editor
/// gives new maps; missions store their own in the map (not read yet) and
/// multiplayer picks from MP_STARTING_RESOURCE. Officers: the single
/// player officer limit.
pub const default_starting: Resources = .{
    .dilithium = 3500,
    .metal = 12500,
    .latinum = 1000,
    .crew = 750,
    .officers = 600,
};

pub fn startingFromConfig(config: *const cfg.Config) Resources {
    var r = default_starting;
    if (config.getFloat("STARTING_DILITHIUM")) |v| r.dilithium = @floatCast(v);
    if (config.getFloat("STARTING_METAL")) |v| r.metal = @floatCast(v);
    if (config.getFloat("STARTING_LATINUM")) |v| r.latinum = @floatCast(v);
    if (config.getFloat("STARTING_CREW")) |v| r.crew = @floatCast(v);
    if (config.getFloat("SINGLE_PLAYER_OFFICER_LIMIT")) |v| r.officers = @floatCast(v);
    return r;
}

test "starting resources from a config" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var c: cfg.Config = .{};
    try cfg.parse(arena.allocator(), &c, "t.h", "int STARTING_DILITHIUM = 100;\nint STARTING_METAL = 7;\n", null);
    const r = startingFromConfig(&c);
    try std.testing.expectEqual(@as(f32, 100), r.dilithium);
    try std.testing.expectEqual(@as(f32, 7), r.metal);
    try std.testing.expectEqual(default_starting.crew, r.crew);
    try std.testing.expect(r.covers(.{ .dilithium = 100 }));
    try std.testing.expect(!r.covers(.{ .dilithium = 101 }));
}
