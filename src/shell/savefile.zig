//! opensa2's saved-game files: `save/s<n>.sav` in the opensa2 folder, as
//! the original names its own (SaveFileInfo::GetNextFreeSaveFilename).
//! A file is two lines of JSON (armada.jsonsave): the header (what the
//! Load and Save screens list, with the format's version), then the
//! mission's state (armada.script.snapshot and the view).
//!
//! Versions: a field added or dropped needs nothing (a field a save lacks
//! keeps its default, one the game no longer has is skipped). A change of
//! meaning (a rename, a new unit, one value split in two) bumps `version`
//! and adds a step to `steps`, which edits the parsed save from the
//! version before; older saves go through every step in turn.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const serial = @import("serial.zig");
const jsonsave = @import("jsonsave.zig");
const Value = std.json.Value;

pub const Error = serial.Error || error{
    /// A save from a development build before JSON saves.
    OldSave,
    /// A save from a newer OpenSA2.
    NewerSave,
};

/// The binary saves of development builds started with this.
pub const old_magic = "OSA2SAVE";
/// The header's `format`.
pub const format = "opensa2-save";
/// The first JSON version: earlier versions were binary.
pub const first_json_version: u32 = 56;
/// Bumped whenever the body's layout changes: older saves then list as
/// unloadable instead of failing half-way through.
/// 2: Game.strings left out.
/// 7: planet bases: Entity.orbit, Job.orbit.
/// 8: fleets warp/formation, special forces recruiting, log removal, cutscene far clip.
/// 9: wormhole routes, station path stamps.
/// 10: planet shields (Entity.planet_shield).
/// 11: colonising (Entity.colonizer, colony_budget, colony_wait, land_from; Duty.land; World.pods).
/// 12: colony pods fly straight down (Pod without the orbit phases).
/// 13: one freighter mines a moon at a time (Entity.miner, mine_waiting, extracting).
/// 14: objectives visibility calls (Presentation.objectives_calls, ViewSave.objectives_calls_seen).
/// 15: race mining modifier (RaceCrew.mining in World.race_crew).
/// 16: instant action saves (Header.players; a body without a script).
/// 17: instant action players' colours (Player.colour).
/// 18: instant action options (World.fog, unlimited, unlimited_amounts).
/// 19: builds paid when they start (Entity.build_paid, Job.paid, World.shortfalls).
/// 20: instant action AI (ai.State difficulty, race, strategy, explored, explorers, tech_level; World cost_factor, build_factor, gang_tick).
/// 25: instant action ends (World.to_the_death, alive_teams, game_over, game_over_tick, victors).
/// 26: instant action game options (World damage_scale .. cease_fire_over, RaceCrew.max_officer_multiplier).
/// 27: strike forces (Entity.ai_rolled; ai.State.last_think).
/// 28: comm panel giving (World.allow_give, instant_trade, team_race).
/// 29: capture orders (Entity.capture, beaming, capture_timer).
/// 30: priority repair (Entity.priority_repair).
/// 31: deep space path planning (PathConfig.deep_space).
/// 32: races that may not trade (RaceCrew.can_trade).
/// 33: transporter race flags (RaceCrew.can_commandeer, can_be_commandeered).
/// 34: shortfalls announced once per item (Entity.shortfall_item, shortfall_said).
/// 35: announcements (World.announcements, Entity.nebula_warned).
/// 36: artillery (Shot.aim, Ordnance.blast, World.shockwaves).
/// 37: special weapons (World.black_holes, temporals, drains, mines; Entity.pending_special, paused, effect timers, toggles; Duty.special; Blast look; Weapon.hit_chances).
/// 38: combat (Ordnance.sprite_duration, length; ObjectType crew loss, hit tables, hero; Hit.hull).
/// 39: Shot.dir (misses fly straight on).
/// 40: Entity.exit_from, exit_point, exit_dir, exit_goal (leaving the shipyard).
/// 41: Entity.repair_since, dock_stage (repair queue).
/// 42: Entity.spline, spline_t (into the repair line along a curve).
/// 43: Entity.stretch (through a wormhole).
/// 44: Entity.anim (event-driven model animation).
/// 45: build queues hold 10 items (Entity.queue).
/// 46: FormationGroup.attack (attacking in formation).
/// 47: ai.State entry_strength, peak_strength, tough (acting tough).
/// 48: Entity.wormhole_team (SetWormholeTeam).
/// 49: Entity.pitch (nose up or down towards the height it goes to).
/// 50: Entity.formation (each ship keeps its own formation).
/// 51: script log switches are no longer saved.
/// 52: Entity.wormhole_delete (SetWormholeDeleteOnTransport).
/// 53: Entity.scout_fleeing (scouts flee when attacked).
/// 54: Entity.scout_centre, scout_radius (scouting area).
/// 55: ai.State.style (the original computer player or OpenSA2).
/// 56: JSON saves (first_json_version); from here on old saves migrate.
pub const version: u32 = 56;

/// A migration from `to - 1` to `to`: it edits the parsed header and
/// (when the whole save is read) the body. `arena` holds the tree.
pub const Step = struct {
    to: u32,
    header: ?*const fn (arena: Allocator, header: *Value) Error!void = null,
    body: ?*const fn (arena: Allocator, body: *Value) Error!void = null,
};

/// In order of `to`, each above first_json_version and at most `version`.
pub const steps: []const Step = &.{};

/// Runs the steps after `from` on the header (and the body when given).
pub fn migrate(arena: Allocator, from: u32, header: ?*Value, body: ?*Value, chain: []const Step) Error!void {
    for (chain) |st| {
        if (st.to <= from) continue;
        if (header) |h| if (st.header) |f| try f(arena, h);
        if (body) |b| if (st.body) |f| try f(arena, b);
    }
}
pub const folder = "save";

/// The original's header type tags (HeaderLoadResult): single player
/// saves show their description and date; the others a type label.
pub const Kind = enum(u32) {
    single = 0x4c474e53, // "SNGL"
    instant_action = 0x494e5354, // "INST" (big-endian in the original)
    multiplayer = 0x4d4c5459, // "MLTY"
    replay = 0x52504c59, // "RPLY"
    _,
};

pub const Header = struct {
    kind: Kind = .single,
    /// Seconds since 1970 (UTC) when saved.
    time: i64 = 0,
    /// The name typed on the Save screen (at most 40 characters).
    description: []const u8 = "",
    /// The mission (its missions/<stem>S.dsl); for instant action the
    /// map file ("mp04pie.bzn").
    mission: []const u8 = "",
    /// Instant action: the players as set up (player 1 is the human).
    players: []const Player = &.{},
    /// Campaign and mission index when it is a campaign mission (else -1).
    campaign: i32 = -1,
    index: i32 = -1,
};

pub const Player = struct {
    race: []const u8,
    side: u8,
    /// TeamColor index (0: not chosen).
    colour: u8 = 0,
};

const Ctx = struct {
    arena: Allocator,
    gpa: Allocator,
    pub fn jsonPtr(_: Ctx, comptime T: type, _: *const T) Error!jsonsave.PtrId {
        @compileError("no pointers in a save header");
    }
    pub fn jsonFromPtr(_: Ctx, comptime T: type, _: jsonsave.PtrId) Error!*const T {
        @compileError("no pointers in a save header");
    }
};

/// The first line: `{"format": ..., "version": ..., "header": {...}}`.
pub fn writeHeader(w: *std.Io.Writer, h: Header) Error!void {
    var jw: std.json.Stringify = .{ .writer = w };
    const ctx: Ctx = .{ .arena = undefined, .gpa = undefined };
    try jw.beginObject();
    try jw.objectField("format");
    try jw.write(format);
    try jw.objectField("version");
    try jsonsave.write(&jw, ctx, version);
    try jw.objectField("header");
    try jsonsave.write(&jw, ctx, h);
    try jw.endObject();
    try w.writeByte('\n');
}

pub const Loaded = struct {
    header: Header,
    /// The version it was saved with (the body still has to be migrated
    /// from it: migrateBody).
    version: u32,
};

/// Reads the header line (up to the reader's buffer) and migrates it;
/// strings go to `arena`. The reader is left at the body.
pub fn readHeader(r: *std.Io.Reader, arena: Allocator) Error!Loaded {
    const start = r.peek(old_magic.len) catch return error.BadSave;
    if (std.mem.eql(u8, start, old_magic)) return error.OldSave;
    const line = r.takeDelimiterInclusive('\n') catch return error.BadSave;
    var v = try jsonsave.parse(arena, line);
    if (v != .object) return error.BadSave;
    const f = v.object.get("format") orelse return error.BadSave;
    if (f != .string or !std.mem.eql(u8, f.string, format)) return error.BadSave;
    var from: u32 = 0;
    const ctx: Ctx = .{ .arena = arena, .gpa = arena };
    try jsonsave.readInto(v.object.get("version") orelse return error.BadSave, ctx, &from);
    if (from < first_json_version) return error.OldSave;
    if (from > version) return error.NewerSave;
    const hv = v.object.getPtr("header") orelse return error.BadSave;
    try migrate(arena, from, hv, null, steps);
    var h: Header = .{};
    try jsonsave.readInto(hv.*, ctx, &h);
    return .{ .header = h, .version = from };
}

/// Parses the body (the rest after the header line) into `arena` and
/// migrates it from `from`.
pub fn readBody(arena: Allocator, bytes: []const u8, from: u32) Error!Value {
    var v = try jsonsave.parse(arena, bytes);
    try migrate(arena, from, null, &v, steps);
    return v;
}

/// One file in the save folder.
pub const Entry = struct {
    /// File name within the folder ("s3.sav").
    name: []const u8,
    /// Null when the header cannot be read (game_type_unloadable).
    header: ?Header,
};

/// The `*.sav` files in `dir` (the save folder), in name order (the
/// original takes directory order; on its NTFS folders that is by name).
pub fn list(io: Io, dir: Io.Dir, arena: Allocator) ![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file or !std.ascii.endsWithIgnoreCase(e.name, ".sav")) continue;
        const name = try arena.dupe(u8, e.name);
        const header = blk: {
            var file = dir.openFile(io, name, .{}) catch break :blk null;
            defer file.close(io);
            var buf: [64 * 1024]u8 = undefined;
            var fr = file.reader(io, &buf);
            break :blk if (readHeader(&fr.interface, arena)) |l| l.header else |_| null;
        };
        try out.append(arena, .{ .name = name, .header = header });
    }
    std.mem.sort(Entry, out.items, {}, struct {
        fn less(_: void, a: Entry, b: Entry) bool {
            return number(a.name) < number(b.name) or (number(a.name) == number(b.name) and std.mem.lessThan(u8, a.name, b.name));
        }
    }.less);
    return out.items;
}

/// n of "s<n>.sav" (max for other names, so they sort last).
fn number(name: []const u8) u32 {
    if (name.len < 6 or (name[0] != 's' and name[0] != 'S')) return std.math.maxInt(u32);
    return std.fmt.parseInt(u32, name[1 .. name.len - 4], 10) catch std.math.maxInt(u32);
}

/// The first free "s<n>.sav" (n from 0).
pub fn nextFreeName(entries: []const Entry, buf: []u8) []const u8 {
    var n: u32 = 0;
    while (true) : (n += 1) {
        const name = std.fmt.bufPrint(buf, "s{d}.sav", .{n}) catch return "s.sav";
        var taken = false;
        for (entries) |e| {
            if (std.ascii.eqlIgnoreCase(e.name, name)) taken = true;
        }
        if (!taken) return name;
    }
}

/// "YYYY-MM-DD HH:MM" (UTC) for a header's time: opensa2 has no locale
/// format (the original uses LocalizeDateTime).
pub fn formatTime(buf: []u8, time: i64) []const u8 {
    const secs: u64 = @intCast(@max(time, 0));
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour() }) catch "";
}

const testing = std.testing;

test "header round trip and names" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeHeader(&out.writer, .{ .time = 1_700_000_000, .description = "Fed 1", .mission = "a2_fed01", .campaign = 1, .index = 0 });
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var r: std.Io.Reader = .fixed(out.written());
    const h = (try readHeader(&r, arena_state.allocator())).header;
    try testing.expectEqualStrings("Fed 1", h.description);
    try testing.expectEqualStrings("a2_fed01", h.mission);
    try testing.expectEqual(Kind.single, h.kind);
    try testing.expectEqual(@as(i32, 1), h.campaign);
    var buf: [32]u8 = undefined;
    const entries = [_]Entry{ .{ .name = "s0.sav", .header = null }, .{ .name = "s1.sav", .header = null } };
    try testing.expectEqualStrings("s2.sav", nextFreeName(&entries, &buf));
    try testing.expectEqualStrings("2023-11-14 22:13", formatTime(&buf, 1_700_000_000));
}

test "instant action header keeps its players" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const players = [_]Player{ .{ .race = "klingon", .side = 1 }, .{ .race = "borg", .side = 2 } };
    try writeHeader(&out.writer, .{ .kind = .instant_action, .mission = "mp02eye.bzn", .players = &players });
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var r: std.Io.Reader = .fixed(out.written());
    const h = (try readHeader(&r, arena_state.allocator())).header;
    try testing.expectEqual(Kind.instant_action, h.kind);
    try testing.expectEqual(@as(usize, 2), h.players.len);
    try testing.expectEqualStrings("borg", h.players[1].race);
    try testing.expectEqual(@as(u8, 2), h.players[1].side);
}

test "old binary saves and newer saves are told apart" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var old: std.Io.Reader = .fixed(old_magic ++ "\x37\x00\x00\x00");
    try testing.expectError(error.OldSave, readHeader(&old, arena_state.allocator()));
    var newer: std.Io.Reader = .fixed("{\"format\":\"opensa2-save\",\"version\":999999,\"header\":{}}\n{}");
    try testing.expectError(error.NewerSave, readHeader(&newer, arena_state.allocator()));
}

test "migration steps run in turn from the save's version" {
    const S = struct {
        fn renameDesc(arena: Allocator, h: *Value) Error!void {
            try jsonsave.edit.rename(arena, h, "title", "description");
        }
        fn double(arena: Allocator, b: *Value) Error!void {
            _ = arena;
            const x = jsonsave.edit.at(b, &.{"n"}) orelse return;
            const n = std.fmt.parseInt(i64, x.number_string, 10) catch return error.BadSave;
            x.* = .{ .integer = n * 2 };
        }
    };
    const chain = [_]Step{
        .{ .to = 57, .header = S.renameDesc },
        .{ .to = 58, .body = S.double },
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var h = try jsonsave.parse(a, "{\"title\": \"Fed 1\"}");
    var b = try jsonsave.parse(a, "{\"n\": 21}");
    try migrate(a, 56, &h, &b, &chain);
    try testing.expectEqualStrings("Fed 1", h.object.get("description").?.string);
    try testing.expectEqual(@as(i64, 42), b.object.get("n").?.integer);
    // From 57 only the second step runs.
    var b2 = try jsonsave.parse(a, "{\"n\": 5}");
    try migrate(a, 57, null, &b2, &chain);
    try testing.expectEqual(@as(i64, 10), b2.object.get("n").?.integer);
}
