//! Starting and ending: loading the install and a map or mission (with a loading bar), sokol setup, the next mission, cleanup.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sokol = @import("sokol");
const sg = sokol.gfx;
const sapp = sokol.app;
const sglue = sokol.glue;
const sdtx = sokol.debugtext;
const armada = @import("armada");
const render = @import("render");
const math = armada.math;
const sim = armada.sim;
const build_options = @import("build_options");
const state = &@import("state.zig").state;
const link = &@import("link.zig").link;
const AsteroidField = @import("asteroids.zig").AsteroidField;
const ChunkConfig = @import("effects.zig").ChunkConfig;
const DifficultyConfig = @import("state.zig").DifficultyConfig;
const MapState = @import("state.zig").MapState;
const MissionRun = @import("state.zig").MissionRun;
const NebulaCull = @import("state.zig").NebulaCull;
const Overview = @import("camera.zig").Overview;
const Placed = @import("state.zig").Placed;
const PopLevels = @import("state.zig").PopLevels;
const buildSky = @import("models.zig").buildSky;
const buildStars = @import("models.zig").buildStars;
const chatAdd = @import("chat.zig").chatAdd;
const clearChunks = @import("effects.zig").clearChunks;
const closeCineMovie = @import("cutscene.zig").closeCineMovie;
const ensureHud = @import("hud.zig").ensureHud;
const fovy = @import("camera.zig").fovy;
const freeTipCache = @import("tooltips.zig").freeTipCache;
const gameEvent = @import("sound.zig").gameEvent;
const initAsteroidField = @import("asteroids.zig").initAsteroidField;
const loadHotkeys = @import("input.zig").loadHotkeys;
const loadObjectives = @import("panels.zig").loadObjectives;
const loadState = @import("saves.zig").loadState;
const localParticles = @import("effects.zig").localParticles;
const localSprites = @import("effects.zig").localSprites;
const makeCross = @import("effects.zig").makeCross;
const makeRing = @import("effects.zig").makeRing;
const makeSegment = @import("effects.zig").makeSegment;
const mapLight = @import("models.zig").mapLight;
const modelColour = @import("models.zig").modelColour;
const modelFor = @import("models.zig").modelFor;
const resetCamera = @import("camera.zig").resetCamera;
const savePoses = @import("frame.zig").savePoses;
const syncSpawned = @import("models.zig").syncSpawned;
const teamColour = @import("models.zig").teamColour;
const toRender = @import("frame.zig").toRender;
const uiString = @import("tooltips.zig").uiString;

/// Loads the install's indexes and prepares `state`; then `onInit` (with
/// sokol set up) starts the map or mission. `arena` must outlive the run.
pub fn setup(io: Io, gpa: Allocator, arena: Allocator, environ_map: *const std.process.Environ.Map, opts: Options) !void {
    const data_path = opts.data_path;
    const skirmish = opts.skirmish;
    const unit_set = opts.unit_set;
    const mission_stem = opts.mission_stem;
    const initial = opts.initial orelse opts.mission_stem;
    link.embedded = opts.embedded;
    link.settings = opts.settings;
    link.player_name = opts.player_name;
    link.load_state = if (opts.load) |l| l.body else null;
    link.load_version = if (opts.load) |l| l.version else armada.savefile.version;
    link.finished = false;
    link.menu_requested = false;
    link.load_failed = false;
    state.show_objectives = false;
    link.result = null;
    var install = armada.install.open(io, data_path, environ_map) catch |err|
        fail("{s} ({t})", .{ armada.install.explain(err), err });
    const open = armada.files.openDir;
    const bzn_dir = open(io, install.dir, "bzn") catch fail("no bzn folder in {s}", .{install.path});
    const sod_dir = open(io, install.dir, "SOD") catch fail("no SOD folder in {s}", .{install.path});
    var odf_dir = open(io, install.dir, "odf") catch fail("no odf folder in {s}", .{install.path});
    defer odf_dir.close(io);

    var odfs = armada.odf.Database.init(gpa);
    odfs.loadDir(io, odf_dir) catch |err| fail("cannot load ODFs ({t})", .{err});
    var starting = sim.economy.default_starting;
    var max_resources: sim.economy.Resources = .{};
    var overview: Overview = .{};
    var difficulty_cfg: DifficultyConfig = .{};
    var pop_levels: PopLevels = @splat(0);
    var ai_handicap: sim.skirmish.AiHandicap = .{};
    var civilian_rate: f32 = 0.2;
    var combat_cfg: sim.CombatCfg = .{};
    var path_cfg: sim.nav.PathConfig = .{};
    var where_mode: i32 = 3;
    var combat_floor: f32 = -1250;
    var combat_ceiling: f32 = 1250;
    var combat_skinny: [2]f32 = .{ -400, 400 };
    var combat_deep: [2]f32 = .{ -3000, 3000 };
    if (install.dir.readFileAlloc(io, "RTS_CFG.h", arena, .limited(4 * 1024 * 1024))) |src| {
        var config: armada.cfg.Config = .{};
        armada.cfg.parse(arena, &config, "RTS_CFG.h", src, null) catch {};
        starting = sim.economy.startingFromConfig(&config);
        max_resources = sim.economy.maxFromConfig(&config);
        overview = Overview.fromConfig(&config);
        ai_handicap = sim.skirmish.AiHandicap.fromConfig(&config);
        if (config.getFloat("EASY_DAMAGE")) |v| difficulty_cfg.easy_damage = @floatCast(v);
        if (config.getFloat("HARD_DAMAGE")) |v| difficulty_cfg.hard_damage = @floatCast(v);
        if (config.getFloat("EASY_MINING_MODIFIER")) |v| difficulty_cfg.easy_mining = @floatCast(v);
        if (config.getFloat("HARD_MINING_MODIFIER")) |v| difficulty_cfg.hard_mining = @floatCast(v);
        const pop_keys = [_][]const u8{ "cfgPOP_SPARSE", "cfgPOP_LIGHT", "cfgPOP_MEDIUM", "cfgPOP_HEAVY" };
        for (pop_keys, 1..) |k, i| if (config.getFloat(k)) |v| {
            pop_levels[i] = @floatCast(v);
        };
        if (config.getFloat("cfgPLANET_CIVILIAN_RATE_MODIFIER")) |v| civilian_rate = @floatCast(v);
        if (config.getFloat("SHIELD_DAMAGE_PROTECTION")) |v| combat_cfg.shield_protection = @floatCast(v);
        if (config.getFloat("NORMAL_WEAPON_TEAM_COLOR")) |v| state.weapon_team_colour = v != 0;
        if (config.getFloat("cfgFACING_CONSTANT")) |v| combat_cfg.facing_constant = @floatCast(v);
        if (config.getFloat("cfgFACING_WEIGHT")) |v| combat_cfg.facing_weight = @floatCast(v);
        if (config.getFloat("cfgDOGFIGHT_RADIUS_MODIFIER")) |v| combat_cfg.dogfight_radius_modifier = @floatCast(v);
        if (config.getFloat("cfgCLOVERLEAF_RADIUS_MODIFIER")) |v| combat_cfg.cloverleaf_radius_modifier = @floatCast(v);
        if (config.getFloat("ANCHOR_PURSUIT_POINT_ANGLE")) |v| combat_cfg.anchor_pursuit_angle = @floatCast(v);
        readPathConfig(&config, &path_cfg);
        if (config.getFloat("cfgTACTICAL_WHERE_MODE")) |v| where_mode = @intFromFloat(v);
        if (config.getFloat("SHIP_COMBAT_FLOOR")) |v| combat_floor = @floatCast(v);
        if (config.getFloat("SHIP_COMBAT_CEILING")) |v| combat_ceiling = @floatCast(v);
        if (config.getFloat("SKINNY_SHIP_COMBAT_FLOOR")) |v| combat_skinny[0] = @floatCast(v);
        if (config.getFloat("SKINNY_SHIP_COMBAT_CEILING")) |v| combat_skinny[1] = @floatCast(v);
        if (config.getFloat("DEEP_SPACE_SHIP_COMBAT_FLOOR")) |v| combat_deep[0] = @floatCast(v);
        if (config.getFloat("DEEP_SPACE_SHIP_COMBAT_CEILING")) |v| combat_deep[1] = @floatCast(v);
    } else |_| {}
    var culling_distance: f32 = 2800;
    var chunk_cfg: ChunkConfig = .{};
    if (install.dir.readFileAlloc(io, "ART_CFG.h", arena, .limited(4 * 1024 * 1024))) |src| {
        var config: armada.cfg.Config = .{};
        armada.cfg.parse(arena, &config, "ART_CFG.h", src, null) catch {};
        if (config.getFloat("cfgOBJECT_CULLING_DISTANCE")) |d| culling_distance = @floatCast(d);
        chunk_cfg = ChunkConfig.fromConfig(&config);
    } else |_| {}
    const textures = armada.textures.TextureIndex.open(gpa, io, install.dir) catch |err|
        fail("cannot index textures ({t})", .{err});
    var sprite_lib = armada.sprites.Library.init(gpa);
    sprite_lib.loadInstall(io, install.dir) catch |err| std.debug.print("mapview: sprites not loaded ({t})\n", .{err});

    var maps: std.ArrayList([]const u8) = .empty;
    var it = bzn_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .file and std.ascii.endsWithIgnoreCase(entry.name, ".bzn"))
            try maps.append(arena, try arena.dupe(u8, entry.name));
    }
    if (maps.items.len == 0) fail("no maps found", .{});
    std.mem.sort([]const u8, maps.items, {}, struct {
        pub fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.lessThan);

    state.* = .{
        .io = io,
        .gpa = gpa,
        .install = install,
        .starting = starting,
        .overview = overview,
        .culling_distance = culling_distance,
        .chunk_cfg = chunk_cfg,
        .difficulty_cfg = difficulty_cfg,
        .pop_levels = pop_levels,
        .ai_handicap = ai_handicap,
        .civilian_rate = civilian_rate,
        .combat_cfg = combat_cfg,
        .path_cfg = path_cfg,
        .where_mode = where_mode,
        .combat_floor = combat_floor,
        .combat_ceiling = combat_ceiling,
        .combat_skinny = combat_skinny,
        .combat_deep = combat_deep,
        .palette = if (install.dir.readFileAlloc(io, "Armada.pal", arena, .limited(4096))) |pal|
            (if (armada.palette.decode(pal)) |pp| pp.colours else |_| null)
        else |_|
            null,
        .skirmish = if (skirmish) |sk| blk: {
            var s = sk;
            s.units = unit_set;
            s.resources = starting;
            s.max = max_resources;
            break :blk s;
        } else null,
        .bzn_dir = bzn_dir,
        .techtree_dir = open(io, install.dir, "techtree") catch null,
        .sod_dir = sod_dir,
        .textures = textures,
        .sprite_lib = sprite_lib,
        .odfs = odfs,
        .maps = maps.items,
        .initial = initial,
        .mission_stem = mission_stem,
    };
    state.hotkeys = loadHotkeys(arena, io, install.dir);
    if (state.skirmish != null) {
        if (armada.files.openDir(io, install.dir, "AI")) |ai_dir| {
            var d = ai_dir;
            defer d.close(io);
            if (armada.files.openDir(io, d, "AIPs")) |aips_dir| {
                var a = aips_dir;
                defer a.close(io);
                state.aip_library = sim.aip.loadLibrary(arena, io, a) catch .{};
            } else |_| {}
        } else |_| {}
    }
    if (mission_stem) |stem| {
        state.mission_map = armada.script.host.missionMap(arena, io, bzn_dir, stem) catch fail("no map for mission {s}", .{stem});
        state.initial = state.mission_map;
    }

    // SOD files by lowercased stem, for ODF -> model lookup.
    var walker = try sod_dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.ascii.endsWithIgnoreCase(entry.basename, ".sod")) continue;
        const stem = entry.basename[0 .. entry.basename.len - 4];
        const key = try std.ascii.allocLowerString(arena, stem);
        const gop = try state.sod_files.getOrPut(arena, key);
        // Prefer the top-level file over SOD/Software copies.
        if (!gop.found_existing or std.mem.indexOfScalar(u8, entry.path, std.fs.path.sep) == null)
            gop.value_ptr.* = try arena.dupe(u8, entry.path);
    }
}

pub fn onInit() callconv(.c) void {
    if (!link.embedded) {
        sg.setup(render.gfxDesc());
        var fonts: [8]sdtx.FontDesc = @splat(.{});
        fonts[0] = sdtx.fontOric();
        sdtx.setup(.{ .fonts = fonts, .logger = .{ .func = render.log.func } });
    }
    state.renderer = render.Renderer.init(state.gpa);
    state.team_colours = armada.teamcolors.load(state.odfs.arena(), &state.odfs) catch &.{};
    state.camera.max_distance = 200_000;
    state.types = .init(state.gpa, &state.odfs);
    if (state.skirmish) |sk| state.types.options.trek_physics = sk.trek_physics;
    state.sizes = sim.types.Sizes.init(state.gpa, state.io, state.sod_dir) catch fail("cannot index SOD files", .{});
    state.types.sizes = &state.sizes;
    state.ring = makeRing(.{ 0.3, 1, 0.4, 0.9 }) catch fail("out of memory", .{});
    state.post_up = render.Renderer.makeLines(&.{ .{ .position = .{ 0, 0, 0 }, .color = .{ 0, 1, 0, 1 } }, .{ .position = .{ 0, 1, 0 }, .color = .{ 0, 1, 0, 1 } } });
    state.post_down = render.Renderer.makeLines(&.{ .{ .position = .{ 0, 0, 0 }, .color = .{ 0.2, 0.45, 1, 1 } }, .{ .position = .{ 0, 1, 0 }, .color = .{ 0.2, 0.45, 1, 1 } } });
    state.hud_ui = render.ui.Ui.init();
    state.audio = render.audio.Audio.init(state.gpa, state.io, state.install.dir) catch |err| blk: {
        std.debug.print("mapview: no sound ({t})\n", .{err});
        break :blk null;
    };
    state.cross = makeCross() catch fail("out of memory", .{});
    state.beam_hit = makeSegment(.{ 1, 0.45, 0.2, 1 });
    state.beam_miss = makeSegment(.{ 0.7, 0.35, 0.25, 0.5 });
    state.torpedo = makeSegment(.{ 1, 0.9, 0.5, 1 });
    state.mining_beam = makeSegment(.{ 0.4, 0.8, 1, 0.7 });

    if (state.initial) |want| {
        for (state.maps, 0..) |m, i| {
            const stem = m[0 .. std.mem.lastIndexOfScalar(u8, m, '.') orelse m.len];
            if (std.ascii.eqlIgnoreCase(stem, want) or std.ascii.eqlIgnoreCase(m, want)) {
                state.index = i;
                break;
            }
        }
    }
    beginLoad(state.index);
}

/// A map load shown on the loading screen: the models of the map's
/// objects are built a few per frame (the bar's progress, as the game's
/// LoadBarNext steps it), then the map itself.
pub const LoadJob = struct {
    index: usize,
    names: std.ArrayList([]u8) = .empty,
    next: usize = 0,

    pub fn deinit(self: *LoadJob) void {
        for (self.names.items) |n| state.gpa.free(n);
        self.names.deinit(state.gpa);
    }
};

pub fn beginLoad(index: usize) void {
    var job: LoadJob = .{ .index = index };
    collect: {
        var arena_state = std.heap.ArenaAllocator.init(state.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const bytes = state.bzn_dir.readFileAlloc(state.io, state.maps[index], arena, .limited(256 * 1024 * 1024)) catch break :collect;
        const bzn = armada.bzn.parse(arena, bytes) catch break :collect;
        for (bzn.objects) |o| {
            var dup = false;
            for (job.names.items) |n| if (std.ascii.eqlIgnoreCase(n, o.odf)) {
                dup = true;
                break;
            };
            if (dup) continue;
            const copy = state.gpa.dupe(u8, o.odf) catch continue;
            job.names.append(state.gpa, copy) catch state.gpa.free(copy);
        }
    }
    state.loading = job;
}

/// How far the load is (LoadBarComputeFraction): models built of those
/// to build, the map itself the last step.
pub fn loadFraction(job: *const LoadJob) f32 {
    const total = job.names.items.len + 1;
    return @as(f32, @floatFromInt(job.next)) / @as(f32, @floatFromInt(total));
}

/// One frame of the loading screen (RenderLoopAssetLoadStatusUpdate
/// 0x598ba0): the "LoadAssets" scene, the mbg02 background with the
/// logo model ("LOADING") in front of the camera, and the progress bar
/// along the bottom: 20 in from the sides, 25 up, 10 high, in
/// (0, 0.8, 0.99) at 0.8 alpha, as wide as the fraction done. Then a
/// slice of the loading itself.
pub fn loadingFrame() void {
    const job = &state.loading.?;
    const w = sapp.widthf();
    const h = sapp.heightf();
    var action: sg.PassAction = .{};
    action.colors[0] = .{ .load_action = .CLEAR, .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 1 } };
    sg.beginPass(.{ .action = action, .swapchain = sglue.swapchain() });
    const proj = state.renderer.projection(fovy, w / @max(h, 1), 1, 20000);
    const light: render.Light = .{ .time = state.time };
    if (modelFor("mbg02")) |bg| if (bg.gpu) |*gpu| {
        // The background surrounds the camera, turned half round
        // (Matrix34SetPositionAndRotation with pi).
        const k = 5000 / @max(gpu.radius, 1);
        const mtx = math.mul(math.rotationY(std.math.pi), math.scaling(k));
        state.renderer.drawModel(gpu, proj, mtx, bg.chain_matrices, light, .solid);
        state.renderer.drawModel(gpu, proj, mtx, bg.chain_matrices, light, .additive);
    };
    if (modelFor("logo")) |lg| if (lg.gpu) |*gpu| {
        // 700 in front of the camera.
        const mtx = math.mul(math.translation(.{ 0, 0, -700 }), math.scaling(lg.scale));
        state.renderer.drawModel(gpu, proj, mtx, lg.chain_matrices, light, .solid);
        state.renderer.drawModel(gpu, proj, mtx, lg.chain_matrices, light, .additive);
    };
    if (state.load_white == null) {
        var pixel = [4]u8{ 255, 255, 255, 255 };
        state.load_white = render.ui.makeTexture(.{ .width = 1, .height = 1, .pixels = &pixel, .has_alpha = true }, "load-white");
    }
    state.hud_ui.begin(w, h);
    state.hud_ui.fillWindow(&state.load_white.?, 20, h - 25, @max(w - 40, 0) * loadFraction(job), 10, .{ 0, 0.8, 0.99, 0.8 });
    sdtx.canvas(w / 2, h / 2);
    sdtx.draw();
    sg.endPass();
    sg.commit();

    // A few models per frame, then the map.
    var built: usize = 0;
    while (job.next < job.names.items.len and built < 3) : (built += 1) {
        _ = modelFor(job.names.items[job.next]);
        job.next += 1;
    }
    if (job.next < job.names.items.len) return;
    // One more frame with the bar full before the map's own load.
    if (job.next == job.names.items.len) {
        job.next += 1;
        return;
    }
    const index = job.index;
    job.deinit();
    state.loading = null;
    loadMap(index);
}

/// RTS_CFG.h's path planning and warp-suppression values (keys as in
/// docs/re/warp.md); missing ones keep the stock defaults.
pub fn readPathConfig(config: *const armada.cfg.Config, c: *sim.nav.PathConfig) void {
    const ints = .{
        .{ "DEFAULT_TERRAIN_VALUE", "default_cost" },
        .{ "OFF_MAP_PATHING_COST", "off_map_cost" },
        .{ "cfg_WARP_INHIBITION_COST", "warp_inhibition_cost" },
        .{ "ASTEROID_BELT_PATHING_COST", "asteroid_cost" },
        .{ "BLACKHOLE_PATHING_COST", "black_hole_cost" },
        .{ "cfg_ALMOST_INTRAVERSIBLE", "almost_intraversible" },
    };
    inline for (ints) |kv| if (config.getFloat(kv[0])) |v| {
        @field(c, kv[1]) = @intFromFloat(v);
    };
    const floats = .{
        .{ "WORMHOLE_PATHING_COST", "wormhole_cost" },
        .{ "cfg_WARP_INHIBITION_BUFFER", "warp_inhibition_buffer" },
        .{ "NEBULAE_PATHING_SAFETY_COEFFICIENT", "nebula_safety" },
        .{ "FORMATION_SPACING", "formation_spacing" },
        .{ "BLACKHOLE_PATHING_SAFETY_COEFFICIENT", "black_hole_safety" },
    };
    inline for (floats) |kv| if (config.getFloat(kv[0])) |v| {
        @field(c, kv[1]) = @floatCast(v);
    };
    if (config.getFloat("cfgPLANET_DEWARP_RADIUS_MULTIPLIER")) |v| c.dewarp.planet = @floatCast(v);
    if (config.getFloat("cfgBLACKHOLE_DEWARP_RADIUS_MULTIPLIER")) |v| c.dewarp.black_hole = @floatCast(v);
}

/// Puts `settings` into effect: volumes, and the difficulty's effect on
/// the user. Game speed, scroll rates and selection opacity are read as
/// they are used.
pub fn applySettings() void {
    if (state.audio) |*a| {
        a.music_scale = armada.settings.Settings.gain(link.settings.music_volume);
        a.effects_volume = armada.settings.Settings.gain(link.settings.effects_volume);
        a.voice_volume = armada.settings.Settings.gain(link.settings.voice_volume);
    }
    if (state.map) |*m| {
        // GetDifficultySetting(false): 1 easy, 2 medium, 3 hard; hardcore
        // counts as hard.
        const c = state.difficulty_cfg;
        m.world.user_damage = switch (link.settings.difficulty) {
            0 => c.easy_damage,
            1 => 1,
            else => c.hard_damage,
        };
        m.world.user_mining = switch (link.settings.difficulty) {
            0 => c.easy_mining,
            1 => 1,
            else => c.hard_mining,
        };
    }
}

pub const Options = struct {
    data_path: ?[]const u8 = null,
    initial: ?[]const u8 = null,
    skirmish: ?sim.skirmish.Setup = null,
    unit_set: sim.skirmish.UnitSet = .standard,
    mission_stem: ?[]const u8 = null,
    /// Run inside the host's window (link.zig: Link.embedded).
    embedded: bool = false,
    /// The player's settings and name.
    settings: armada.settings.Settings = .{},
    player_name: []const u8 = "Player",
    /// A saved game to continue: its body (after the save file's header)
    /// and the format version it was saved with.
    load: ?Load = null,

    pub const Load = struct { body: []const u8, version: u32 };
};

/// Closes the install `setup` opened.
pub fn closeInstall(io: Io) void {
    state.install.close(io);
}

/// Once the script has ended the mission and the mission clock has
/// reached the time it gave (AiMission::Update calls DoEndOfMission,
/// which sets RunState to won or lost), an embedded mission finishes
/// with that result for the host.
pub fn endMissionAfterOutcome(m: *const MapState) void {
    _ = m;
    const run = state.mission orelse return;
    const o = run.game.outcome orelse return;
    if (link.embedded and !link.finished and run.mission.state.engine.time >= o.at) {
        link.result = o.success;
        link.finished = true;
    }
}

pub fn stopMission() void {
    const run = state.mission orelse return;
    run.mission.unload();
    run.game.deinit();
    state.gpa.destroy(run.game);
    if (run.assets) |a| a.deinit();
    run.arena.deinit();
    state.gpa.destroy(run);
    state.mission = null;
}

/// Loads the mission's DLLs and runs ScriptInit on the loaded map.
pub fn startMission(m: *MapState, stem: []const u8) !void {
    if (!armada.script.host.supported) return error.MissionsNeed32BitWindowsBuild;
    const run = try state.gpa.create(MissionRun);
    errdefer state.gpa.destroy(run);
    run.* = .{ .arena = .init(state.gpa), .mission = undefined, .game = undefined, .assets = null };
    errdefer run.arena.deinit();
    const arena = run.arena.allocator();
    var dir = try armada.files.openDir(state.io, state.install.dir, "missions");
    defer dir.close(state.io);
    // Teams start with their race's starting resources.
    const map_bytes = try state.bzn_dir.readFileAlloc(state.io, state.mission_map, arena, .limited(256 * 1024 * 1024));
    const map = try armada.bzn.parse(arena, map_bytes);
    try sim.setMissionStarting(&m.world, &state.types, &map, state.starting);
    run.mission = try armada.script.host.Mission.load(arena, state.io, state.install.dir, dir, stem);
    errdefer run.mission.unload();
    // Script call and rule logging is a developer aid (-Ddebug).
    run.mission.state.log_calls = build_options.debug;
    run.mission.state.log_rules = build_options.debug;
    run.game = try state.gpa.create(armada.script.game.Game);
    run.game.* = .init(state.gpa, &m.world, &state.types, m.bzn_paths);
    run.assets = armada.script.assets.Assets.init(state.gpa, state.io, state.install.dir) catch null;
    run.game.assets = run.assets;
    run.mission.attachGame(run.game);
    state.mission = run;
    try run.mission.init();
}

pub fn unloadMap() void {
    stopMission();
    state.pod_trail.clearRetainingCapacity();
    if (state.map) |*m| {
        m.markers.deinit();
        m.paths.deinit();
        m.sprites.deinit(state.gpa);
        m.particles.deinit(state.gpa);
        if (m.sky) |*sky| sky.deinit(state.gpa);
        m.stars.deinit(state.gpa);
        m.grid.deinit();
        for (m.placed.items) |*p| p.deinitBuffers();
        m.placed.deinit(state.gpa);
        m.prev.deinit(state.gpa);
        m.selection.deinit(state.gpa);
        for (&m.groups) |*mgr| for (mgr) |*g| g.deinit(state.gpa);
        m.ghosts.deinit(state.gpa);
        // Shield flashes point at this map's ships.
        state.shield_fx.clearRetainingCapacity();
        state.building_fx.clearRetainingCapacity();
        state.welds.clearRetainingCapacity();
        state.bees.clearRetainingCapacity();
        state.motion_fx.clearRetainingCapacity();
        state.warp_was.clearRetainingCapacity();
        m.world.deinit();
        m.arena.deinit();
        state.map = null;
    }
}

pub fn loadMap(index: usize) void {
    state.director = .{};
    state.minimap.reset();
    unloadMap();
    state.index = index;
    state.error_len = 0;
    loadMapInner(index) catch |err| {
        const msg = std.fmt.bufPrint(&state.error_text, "cannot load {s}: {t}", .{ state.maps[index], err }) catch "cannot load";
        state.error_len = msg.len;
        std.debug.print("mapview: {s}\n", .{msg});
    };
    // Inside the opensa2 shell the window keeps its own title.
    if (link.embedded) return;
    var buf: [256]u8 = undefined;
    const title = std.fmt.bufPrintSentinel(&buf, "mapview - {s} ({d}/{d})", .{ state.maps[index], index + 1, state.maps.len }, 0) catch return;
    sapp.setWindowTitle(title);
}

pub const team_colors = [_][4]f32{
    .{ 0.85, 0.85, 0.85, 1 }, // 0: neutral
    .{ 0.3, 0.6, 1, 1 },
    .{ 1, 0.35, 0.3, 1 },
    .{ 0.3, 1, 0.4, 1 },
    .{ 1, 0.9, 0.3, 1 },
    .{ 0.9, 0.4, 1, 1 },
    .{ 0.3, 1, 1, 1 },
    .{ 1, 0.6, 0.2, 1 },
    .{ 0.6, 0.6, 1, 1 },
};

/// techlvl.odf's `techfile<level>`, else tech1.tt.
pub fn techLevelFile(arena: Allocator, level: u8) []const u8 {
    const obj = state.odfs.resolve(arena, "techlvl.odf") catch return "tech1.tt";
    var buf: [16]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "techfile{d}", .{level}) catch return "tech1.tt";
    const name = obj.getString(key) orelse return "tech1.tt";
    return arena.dupe(u8, name) catch "tech1.tt";
}

pub fn loadMapInner(index: usize) !void {
    var arena_state = std.heap.ArenaAllocator.init(state.gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const bytes = try state.bzn_dir.readFileAlloc(state.io, state.maps[index], arena, .limited(256 * 1024 * 1024));
    // Tech tree: the map's own (campaign), else the base tree.
    const map_stem = state.maps[index][0 .. std.mem.lastIndexOfScalar(u8, state.maps[index], '.') orelse state.maps[index].len];
    const tech: ?*const armada.tt.TechTree = if (state.techtree_dir) |dir| blk: {
        const own = if (state.skirmish == null) armada.sim.economy.loadTechTree(arena, state.io, dir, try std.fmt.allocPrint(arena, "{s}.tt", .{map_stem})) catch null else null;
        // Instant action: the tech level's file (Program::GameOpenPostLoad
        // reads techlvl.odf's techfile<N>, default tech1.tt).
        const base = if (state.skirmish) |sk| techLevelFile(arena, sk.tech_level) else "tech1.tt";
        break :blk own orelse (armada.sim.economy.loadTechTree(arena, state.io, dir, base) catch null) orelse (armada.sim.economy.loadTechTree(arena, state.io, dir, "tech1.tt") catch null);
    } else null;
    const bzn = try armada.bzn.parse(arena, bytes);

    const slots = try armada.bzn.playerSlots(arena, bzn.header);
    const colour_indices = bzn.teamColourIndices();
    var placed: std.ArrayList(Placed) = .empty;
    var instances: std.ArrayList(render.BillboardInstance) = .empty;
    var emitters: std.ArrayList(render.ParticleEmitter) = .empty;
    var markers: std.ArrayList(render.LineVertex) = .empty;
    var nebulae: std.ArrayList(NebulaCull) = .empty;
    var asteroid_fields: std.ArrayList(AsteroidField) = .empty;
    var group_entity: std.ArrayList(usize) = .empty;
    var bmin: math.Vec3 = @splat(std.math.inf(f32));
    var bmax: math.Vec3 = @splat(-std.math.inf(f32));
    state.without_model = 0;

    var world = sim.World.init(state.gpa, std.hash.Wyhash.hash(0, state.maps[index]));
    errdefer world.deinit();
    world.path_cfg = state.path_cfg;
    // Deep space: ships pass above and below planets.
    world.path_cfg.deep_space = if (state.skirmish) |sk| sk.depth == 2 else false;
    world.pop_levels = state.pop_levels;
    world.civilian_rate = state.civilian_rate;
    world.combat_cfg = state.combat_cfg;
    if (state.skirmish) |sk| {
        var with_cfg = sk;
        with_cfg.handicap = state.ai_handicap;
        try sim.skirmish.start(&world, &state.types, &state.odfs, &bzn, with_cfg);
        world.aips = &state.aip_library;
    } else {
        try sim.loadMap(&world, &state.types, &bzn);
        world.setStartingResources(state.starting);
    }
    // Terrain::SetProperMapHeightBounds (0x49be50): ships stay between
    // SHIP_COMBAT_FLOOR and SHIP_COMBAT_CEILING, not the map header's
    // heights; in instant action the map depth picks the SKINNY_ or
    // DEEP_SPACE_ pair instead.
    if (world.bounds) |*b| {
        const depth: u8 = if (state.skirmish) |sk| sk.depth else 1;
        const fc: [2]f32 = switch (depth) {
            0 => state.combat_skinny,
            2 => state.combat_deep,
            else => .{ state.combat_floor, state.combat_ceiling },
        };
        b[0][1] = fc[0];
        b[1][1] = fc[1];
    }
    world.tech = tech;
    errdefer {
        for (placed.items) |*p| p.deinitBuffers();
        placed.deinit(state.gpa);
    }

    for (bzn.objects, 0..) |obj, obj_index| {
        const pos: math.Vec3 = .{ obj.position[0], obj.position[1], -obj.position[2] };
        for (0..3) |i| {
            bmin[i] = @min(bmin[i], pos[i]);
            bmax[i] = @max(bmax[i], pos[i]);
        }
        const info = modelFor(obj.odf);
        if (info) |m| {
            const matrix = math.mul(math.fromStorm3D(obj.transform), math.scaling(m.scale));
            const mobile = m.gpu != null and world.entities.items[obj_index].movement.canMove();
            if (m.gpu != null) try placed.append(state.gpa, .{ .model = m, .matrix = matrix, .team = undefined, .entity = obj_index, .mobile = mobile });
            if (mobile) {
                const p = &placed.items[placed.items.len - 1];
                p.local_sprites = try localSprites(m, false);
                p.local_particles = try localParticles(m, obj.label, false);
                continue;
            }
            // Each static object with sprites is one billboard group, so
            // it can be hidden or faded on its own (fog of war, cutscene
            // culling, nebulae behind nearer ones).
            const is_nebula = if (world.entities.items[obj_index].object_type) |t| t.nebula != null else false;
            const has_sprites = m.sprite_nodes.len > 0;
            const group: u16 = if (has_sprites and group_entity.items.len < std.math.maxInt(u16) - 1) @intCast(group_entity.items.len + 1) else 0;
            if (group > 0) try group_entity.append(arena, obj_index);
            var sprite_radius: f32 = 0;
            for (m.sprite_nodes) |sn| {
                if (sn.damage) continue;
                const node = state.sprite_lib.node(sn.name) orelse continue;
                const sprite = state.sprite_lib.sprite(node.sprite) orelse continue;
                const at = math.transformPoint(matrix, sn.position);
                // The model's scale (ScaleSOD) spreads the sprites out but
                // does not enlarge them: Storm3D draws a sprite node at its
                // own size (ST3D_Sprite::DrawScaled3D).
                try instances.append(arena, .{
                    .position = at,
                    .size = node.extent(),
                    .sprite = sprite,
                    .color = .{ node.colour[0], node.colour[1], node.colour[2], 1 },
                    .animation = state.sprite_lib.animation(node.animation),
                    .group = group,
                });
                sprite_radius = @max(sprite_radius, @sqrt(math.dot(math.sub(at, pos), math.sub(at, pos))) + @max(node.extent()[0], node.extent()[1]) / 2);
            }
            if (group > 0 and is_nebula) try nebulae.append(arena, .{ .entity = obj_index, .position = pos, .radius = sprite_radius, .group = group });
            for (m.emitters, 0..) |em, k| {
                if (em.damage) continue;
                const def = state.sprite_lib.emitter(em.name) orelse continue;
                const p0 = math.transformPoint(matrix, em.position);
                const p1 = math.transformPoint(matrix, math.add(em.position, em.direction));
                try emitters.append(arena, .{
                    .position = p0,
                    .direction = math.normalize(math.sub(p1, p0)),
                    .def = def,
                    .scale = m.scale,
                    .seed = std.hash.Wyhash.hash(k, obj.label),
                });
            }
            if (m.asteroids) |field| if (initAsteroidField(field, m.scale, math.fromStorm3D(obj.transform), obj_index, obj.label)) |af| try asteroid_fields.append(arena, af);
        } else {
            state.without_model += 1;
            const team: usize = @intCast(std.math.clamp(obj.team, 0, team_colors.len - 1));
            try render.renderer.appendCross(arena, &markers, pos, 30, team_colors[team]);
        }
    }

    var path_lines: std.ArrayList(render.LineVertex) = .empty;
    for (bzn.paths) |p| {
        if (p.points.len == 1) {
            const q = p.points[0];
            try render.renderer.appendCross(arena, &path_lines, .{ q[0], q[1], -q[2] }, 60, .{ 1, 0.85, 0.2, 0.9 });
            continue;
        }
        for (p.points[0 .. p.points.len - 1], p.points[1..]) |a, b| {
            try path_lines.append(arena, .{ .position = .{ a[0], a[1], -a[2] }, .color = .{ 1, 0.85, 0.2, 0.9 } });
            try path_lines.append(arena, .{ .position = .{ b[0], b[1], -b[2] }, .color = .{ 1, 0.85, 0.2, 0.9 } });
        }
    }

    if (bzn.objects.len == 0) {
        bmin = .{ 0, 0, 0 };
        bmax = .{ 1000, 0, 1000 };
    }
    // The map's area is its bounds, as for the grid and the game's minimap
    // (RadarComponent 0x4e885c: the longer side, the shorter one centred),
    // not where its objects are: missions keep some off the map. Without
    // bounds, round the objects.
    if (armada.bzn.mapBounds(bzn.header)) |b| {
        bmin = .{ b[0][0], 0, -b[1][2] };
        bmax = .{ b[1][0], 0, -b[0][2] };
    } else for ([_]usize{ 0, 2 }) |i| {
        bmin[i] -= 500;
        bmax[i] += 500;
    }
    const center: math.Vec3 = .{ (bmin[0] + bmax[0]) / 2, 0, (bmin[2] + bmax[2]) / 2 };
    const radius = @max(bmax[0] - bmin[0], bmax[2] - bmin[2]) / 2;

    // The game's map grid: squares of 100 units over the map's bounds (BZN
    // header), in the game's dark orange (ST3D_Colour_Dark_Orange, 0.149
    // 0.128 0; brightened to match the original's screen).
    var grid: std.ArrayList(render.LineVertex) = .empty;
    {
        const square: f32 = 100;
        const bounds = armada.bzn.mapBounds(bzn.header) orelse [2][3]f32{ .{ center[0] - radius, 0, -center[2] - radius }, .{ center[0] + radius, 0, -center[2] + radius } };
        const x0 = bounds[0][0];
        const x1 = bounds[1][0];
        const z0 = bounds[0][2];
        const z1 = bounds[1][2];
        const c: [4]f32 = .{ 0.42, 0.36, 0.0, 0.8 };
        var x = x0;
        while (x <= x1 + 0.5) : (x += square) {
            try grid.append(arena, .{ .position = toRender(.{ x, 0, z0 }), .color = c });
            try grid.append(arena, .{ .position = toRender(.{ x, 0, z1 }), .color = c });
        }
        var z = z0;
        while (z <= z1 + 0.5) : (z += square) {
            try grid.append(arena, .{ .position = toRender(.{ x0, 0, z }), .color = c });
            try grid.append(arena, .{ .position = toRender(.{ x1, 0, z }), .color = c });
        }
    }

    // Header: the first two 100-byte strings are the background and the
    // starfield ODF (e.g. "mbgdk", "ststars.odf").
    var header_strings: [2][]const u8 = .{ "", "" };
    var found: usize = 0;
    for (bzn.header) |v| {
        if (v.tag == .chars and v.data.len == 100 and found < 2) {
            header_strings[found] = v.asString();
            found += 1;
        }
    }
    var sky = buildSky(arena, header_strings[0]) catch null;
    errdefer if (sky) |*k| k.deinit(state.gpa);

    state.map = .{
        .arena = arena_state,
        .light = mapLight(&bzn),
        .sky = sky,
        .stars = try buildStars(arena, header_strings[1], std.hash.Wyhash.hash(0, state.maps[index])),
        .background = header_strings[0],
        .name = bzn.map_name,
        .mission = bzn.mission_class,
        .object_count = bzn.objects.len,
        .path_count = bzn.paths.len,
        .placed = placed,
        .markers = render.Renderer.makeLines(markers.items),
        .paths = render.Renderer.makeLines(path_lines.items),
        .sprites = try state.renderer.makeBillboards(state.io, &state.textures, instances.items),
        .particles = try state.renderer.makeParticles(state.io, &state.textures, &state.sprite_lib, emitters.items),
        .grid = render.Renderer.makeLines(grid.items),
        .center = center,
        .radius = radius,
        .world = world,
        .prev = .empty,
        .nebulae = nebulae.items,
        .asteroid_fields = asteroid_fields.items,
        .group_entity = group_entity.items,
        .nebula_fade = blk: {
            const f = try arena.alloc(f32, group_entity.items.len + 1);
            @memset(f, 1);
            break :blk f;
        },
    };
    // Map objects come first; skirmish starting units get their models
    // like objects built during play.
    try state.map.?.prev.resize(state.gpa, bzn.objects.len);
    for (&state.map.?.team_rgb, 0..) |*c, i| c.* = teamColour(slots, colour_indices, @intCast(i));
    state.map.?.team_map_rgb = state.map.?.team_rgb;
    if (bzn.teamMapColourIndices()) |idx| if (state.skirmish == null) {
        for (&state.map.?.team_map_rgb, 0..) |*c, i| if (i < idx.len) {
            if (armada.teamcolors.byIndex(state.team_colours, idx[i])) |x| c.* = x;
        };
    };
    state.map.?.player_map_rgb = state.map.?.team_map_rgb[1];
    for (state.map.?.placed.items) |*pl| pl.team = modelColour(&state.map.?, &state.map.?.world.entities.items[pl.entity]);
    syncSpawned(&state.map.?);
    savePoses(&state.map.?);
    // The player's own start spot (Camera_<spot>): random or chosen
    // placement can give the player any of them.
    state.map.?.start = if (state.skirmish) |sk| sim.skirmish.startPoint(&bzn, if (sk.players.len > 0 and sk.players[0].start > 0) sk.players[0].start else 1) else null;
    state.map.?.player_race = if (state.skirmish) |sk| sk.players[0].race else if (slots.len > 1 and slots[1].race.len > 0) try arena.dupe(u8, slots[1].race) else "federation";
    ensureHud(state.map.?.player_race);
    if (state.skirmish == null) state.map.?.objectives = loadObjectives(arena, map_stem) catch "";
    state.map.?.bzn_paths = bzn.paths;
    state.map.?.slots = slots;
    applySettings();
    state.map.?.stardate = bzn.stardate();
    // Battles away from planets are named after the map (its title key,
    // localised by the Admiral's Log).
    state.map.?.world.battle_place = bzn.map_name;
    if (state.mission_stem) |stem| if (std.ascii.eqlIgnoreCase(state.mission_map, state.maps[index])) {
        startMission(&state.map.?, stem) catch |err| {
            stopMission();
            const msg = std.fmt.bufPrint(&state.error_text, "mission {s}: {t}", .{ stem, err }) catch "mission failed";
            state.error_len = msg.len;
            std.debug.print("mapview: {s}\n", .{msg});
        };
        if (link.load_state) |saved| if (state.mission != null) {
            link.load_state = null;
            loadState(&state.map.?, saved) catch |err| {
                // Half-loaded state is no game: the host goes back to its
                // menu and says why.
                std.debug.print("mapview: cannot load the saved game ({t})\n", .{err});
                stopMission();
                link.load_failed = true;
                if (link.embedded) link.finished = true;
                const msg = std.fmt.bufPrint(&state.error_text, "cannot load the saved game ({t})", .{err}) catch "cannot load the saved game";
                state.error_len = msg.len;
            };
        };
    };
    if (state.skirmish != null) if (link.load_state) |saved| {
        link.load_state = null;
        loadState(&state.map.?, saved) catch |err| {
            std.debug.print("mapview: cannot load the saved game ({t})\n", .{err});
            link.load_failed = true;
            if (link.embedded) link.finished = true;
            const msg = std.fmt.bufPrint(&state.error_text, "cannot load the saved game ({t})", .{err}) catch "cannot load the saved game";
            state.error_len = msg.len;
        };
    };
    // Nothing heard yet (a loaded game: what it had destroyed is old).
    state.heard_destroyed = state.map.?.world.destroyed.items.len;
    state.chunked_destroyed = state.heard_destroyed;
    // Race music: multiplayer track for skirmishes, else single player.
    if (state.audio) |*a| if (sim.skirmish.raceOdf(state.map.?.player_race)) |race_odf| {
        if (state.odfs.resolve(state.gpa, race_odf)) |obj_const| {
            var obj = obj_const;
            defer armada.odf.deinitObject(&obj, state.gpa);
            const key = if (state.skirmish != null) "multiPlayerMusic" else "singlePlayerMusic";
            if (obj.getString(key)) |track| a.playMusic(track);
        } else |_| {}
    };
    resetCamera();
}

/// The player's home in a mission: their starbase, else their first
/// station, else their first unit. (Maps list scripted cutscene ships
/// first: fed01's first team-1 object is the Enterprise, parked
/// mid-map for the intro, while its base is in a corner.)
pub fn homeOf(m: *const MapState) ?usize {
    var station: ?usize = null;
    var any: ?usize = null;
    for (m.world.entities.items, 0..) |e, i| {
        if (!e.alive or e.team != 1) continue;
        const t = e.object_type orelse continue;
        if (t.kind == .starbase) return i;
        if (station == null and sim.types.isStation(t.kind)) station = i;
        if (any == null) any = i;
    }
    return station orelse any;
}

pub fn onCleanup() callconv(.c) void {
    // The game's cursor goes with the mission: give the host (opensa2's
    // shell) the system pointer back.
    if (state.os_cursor_hidden) {
        sapp.showMouse(true);
        state.os_cursor_hidden = false;
    }
    clearChunks();
    state.chat = null;
    state.chat_count = 0;
    state.event_times.deinit(state.gpa);
    state.event_times = .empty;
    state.mark_count = 0;
    state.event_location_count = 0;
    state.event_next = 0;
    freeTipCache();
    closeCineMovie();
    if (state.placement_grid) |*g| g.deinit();
    state.placement_grid = null;
    if (state.bink_tables) |t| state.gpa.destroy(t);
    state.bink_tables = null;
    state.bink_tables_tried = false;
    unloadMap();
    // The formation shapes (AI/formations/*.frm) are read on the first
    // formation move and kept for the run.
    if (state.formations) |*f| f.arena.deinit();
    state.formations = null;
    if (state.ui_strings) |a| a.deinit();
    var it = state.models.iterator();
    while (it.next()) |e| {
        state.gpa.free(e.key_ptr.*);
        if (e.value_ptr.*) |m| {
            if (m.gpu) |*g| g.deinit(state.gpa);
            for (m.sprite_nodes) |sn| state.gpa.free(sn.name);
            state.gpa.free(m.sprite_nodes);
            for (m.emitters) |em| state.gpa.free(em.name);
            state.gpa.free(m.emitters);
            for (m.hardpoints) |hp| state.gpa.free(hp.name);
            state.gpa.free(m.hardpoints);
            if (m.arena) |*a| a.deinit();
            state.gpa.destroy(m);
        }
    }
    state.models.deinit(state.gpa);
    state.anim_scratch.deinit(state.gpa);
    state.anim_scratch = .empty;
    state.nebula_lights.deinit(state.gpa);
    state.nebula_lights = .empty;
    {
        var rt = state.race_tints.keyIterator();
        while (rt.next()) |k| state.gpa.free(k.*);
        state.race_tints.deinit(state.gpa);
        state.race_tints = .empty;
    }
    state.ring.deinit();
    state.post_up.deinit();
    state.post_down.deinit();
    state.cross.deinit();
    state.beam_hit.deinit();
    state.beam_miss.deinit();
    state.torpedo.deinit();
    state.mining_beam.deinit();
    if (state.hud) |*hd| hd.deinit();
    state.hud_ui.deinit();
    if (state.audio) |*a| a.deinit();
    var ex_it = state.explosions.iterator();
    while (ex_it.next()) |e| {
        state.gpa.free(e.key_ptr.*);
        if (e.value_ptr.*) |x| {
            x.sprites.deinit(state.gpa);
            if (x.sound.len > 0) state.gpa.free(x.sound);
            state.gpa.destroy(x);
        }
    }
    state.explosions.deinit(state.gpa);
    var art_it = state.effect_art.iterator();
    while (art_it.next()) |a| {
        state.gpa.free(a.key_ptr.*);
        if (a.value_ptr.*) |*pt| pt.deinit(state.gpa);
    }
    state.effect_art.deinit(state.gpa);
    state.shield_fx.deinit(state.gpa);
    state.building_fx.deinit(state.gpa);
    state.welds.deinit(state.gpa);
    state.bees.deinit(state.gpa);
    state.motion_fx.deinit(state.gpa);
    state.pod_trail.deinit(state.gpa);
    state.select_phase.deinit(state.gpa);
    state.warp_was.deinit(state.gpa);
    state.minimap.deinit();
    state.types.deinit();
    state.sizes.deinit();
    state.renderer.deinit();
    state.textures.deinit(state.io);
    state.sprite_lib.deinit();
    state.odfs.deinit();
    if (link.embedded) {
        // The host goes on: give back what `setup` opened.
        state.bzn_dir.close(state.io);
        state.sod_dir.close(state.io);
        if (state.techtree_dir) |d| d.close(state.io);
        state.install.close(state.io);
        return;
    }
    sdtx.shutdown();
    sg.shutdown();
}

pub fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("mapview: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

/// Instant action's end (GameTypeGeneral, the world's `to_the_death`).
/// While it goes on, the player without crafts is told once that they
/// were eliminated (GameTypeToTheDeath 0x47dbf0: EVENTS_ELIMINATED, the
/// LocalEliminated voice), and the message goes when they have a craft
/// again. At the end (GameOver 0x47d630): fog and shroud lift, the
/// winner hears LocalVictorious and reads EVENTS_VICTORY, with the other
/// victorious players in the chat under GT_Also_Victorious; the others
/// hear LocalVanquished and read EVENTS_FAILURE under the victors'
/// names (GT_Victorious). 60 s later the game ends for the host.
pub fn endSkirmishAfterOutcome(m: *MapState) void {
    const w = &m.world;
    if (!w.to_the_death or state.mission != null) return;
    const race = if (state.skirmish) |sk| (if (sk.players.len > 0) sk.players[0].race else m.player_race) else m.player_race;
    // CeaseFireMonitor: the one minute warning and the end, once each
    // (a game loaded later does not hear them again).
    const now = @as(f32, @floatFromInt(w.tick)) * sim.dt;
    if (w.cease_fire_warned and !state.cease_fire_warned) {
        state.cease_fire_warned = true;
        if (w.cease_fire_until - now > 55) gameEvent("CeaseFireOneMinuteWarning", race);
    }
    if (w.cease_fire_over and w.cease_fire_until > 0 and !state.cease_fire_over) {
        state.cease_fire_over = true;
        if (now - w.cease_fire_until < 5) gameEvent("CeaseFireOver", race);
    }
    if (!w.game_over) {
        if (w.tick == 0) return;
        const out = w.alive_teams & 0b10 == 0;
        if (out and !state.eliminated) {
            state.game_end_text = uiString("EVENTS_ELIMINATED", "You were eliminated.");
            gameEvent("LocalEliminated", race);
        } else if (!out and state.eliminated) state.game_end_text = "";
        state.eliminated = out;
        return;
    }
    if (!state.game_end_shown) {
        state.game_end_shown = true;
        w.fog = false;
        state.minimap.explored = @splat(true);
        const won = w.victors & 0b10 != 0;
        // DisplayVictoriousPlayers (0x47d6f0): a header, then each other
        // victorious player as begin + name + end; nothing without one.
        if (state.skirmish) |sk| {
            var any = false;
            for (sk.players, 1..) |p, i| {
                if (i == 1 or i >= 16 or w.victors & (@as(u16, 1) << @intCast(i)) == 0) continue;
                if (!any) chatAdd(uiString(if (won) "GT_Also_Victorious" else "GT_Victorious", if (won) "Other Victorious Players Are:" else "Victorious Players Are:"), .{ 1, 1, 1, 1 });
                any = true;
                var buf: [128]u8 = undefined;
                const line = std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ uiString("GT_Victorious_Player_Begin", "    "), p.name, uiString("GT_Victorious_Player_End", "") }) catch p.name;
                chatAdd(line, .{ 1, 1, 1, 1 });
            }
        }
        // The event's own text goes to the chat as well (ComputerVoice).
        state.game_end_text = if (won) uiString("EVENTS_VICTORY", "You are victorious!") else uiString("EVENTS_FAILURE", "You are vanquished.");
        gameEvent(if (won) "LocalVictorious" else "LocalVanquished", race);
    }
    // GameTypeGeneral::Simulate: 60 s after the end the game closes.
    const elapsed = @as(f32, @floatFromInt(w.tick -| w.game_over_tick)) * sim.dt;
    if (link.embedded and !link.finished and elapsed >= 60) {
        link.result = w.victors & 0b10 != 0;
        link.finished = true;
    }
}

/// Gives the host the system pointer while its menu is up (the game's
/// own cursor comes back on the next frame).
pub fn showSystemCursor() void {
    if (state.os_cursor_hidden) {
        sapp.showMouse(true);
        state.os_cursor_hidden = false;
    }
}

/// The mission's sound, for the host's menu buttons.
pub fn audio() ?*render.audio.Audio {
    return if (state.audio) |*a| a else null;
}
