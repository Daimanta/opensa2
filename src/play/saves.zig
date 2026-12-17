//! Saving and loading the running mission or skirmish and the view (the save file's body, JSON).

const std = @import("std");
const Io = std.Io;
const armada = @import("armada");
const render = @import("render");
const sim = armada.sim;
const state = &@import("state.zig").state;
const link = &@import("link.zig").link;
const MapState = @import("state.zig").MapState;
const MissionRun = @import("state.zig").MissionRun;
const SavedCamera = @import("camera.zig").SavedCamera;
const applySettings = @import("setup.zig").applySettings;
const minimap_res = @import("minimap.zig").minimap_res;
const placedIndexOf = @import("models.zig").placedIndexOf;
const savePoses = @import("frame.zig").savePoses;
const syncSpawned = @import("models.zig").syncSpawned;

/// What the view adds to a saved mission: the camera, the selection and
/// control groups (as entity ids), the explored map and the remembered
/// objects, and the cutscene and objectives bookkeeping.
pub const ViewSave = struct {
    camera: render.OrbitCamera = .{},
    overview_height: f32 = 0,
    selection: []const u32 = &.{},
    groups: [2][10][]const u32 = @splat(@splat(&.{})),
    explored: [minimap_res * minimap_res]bool = @splat(false),
    ghosts: []const bool = &.{},
    ship_filter: u2 = 0,
    station_filter: u2 = 0,
    stardate: ?f32 = null,
    show_objectives: bool = false,
    shot_time: f32 = 0,
    shot_serial: u32 = 0,
    saved_camera: ?SavedCamera = null,
    objectives_shown: bool = false,
    /// The script's objectives visibility calls handled so far.
    objectives_calls_seen: u32 = 0,
    start_objectives_done: bool = false,
    outcome_tick: ?u64 = null,
};

pub fn snapshotCtx(run: *MissionRun) armada.script.snapshot.Ctx {
    return .{ .arena = run.arena.allocator(), .gpa = state.gpa, .table = &state.types, .machine = run.mission.machine, .game = run.game };
}

/// The players of the running skirmish (none in a mission).
pub fn skirmishPlayers() []const sim.skirmish.Player {
    const sk = state.skirmish orelse return &.{};
    return sk.players;
}

/// Whether the player may save now (SaveGameEnabled): a mission is
/// running, no cutscene, not hardcore, and the script has not turned
/// saving off.
pub fn canSave() bool {
    if (state.map == null) return false;
    // A skirmish has no script: it can always be saved.
    const run = state.mission orelse return state.skirmish != null;
    const p = &run.game.presentation;
    return !p.cineractive and p.save_enabled and link.settings.difficulty < 3;
}

/// Pointers in a skirmish's world: object types only (no script, no AI
/// plans, no mission paths).
pub fn skirmishCtx(m: *MapState) armada.script.snapshot.Ctx {
    return .{ .arena = m.arena.allocator(), .gpa = state.gpa, .table = &state.types };
}

/// Writes the running mission and the view (the save file's body): one
/// JSON object, `world` (and for a mission `machine`, `script`, `game`)
/// and `view`.
pub fn saveState(w: *std.Io.Writer) !void {
    const m = &(state.map orelse return error.NoMission);
    const run_ = state.mission;
    if (run_ == null and state.skirmish == null) return error.NoMission;
    const ctx = if (run_) |run| snapshotCtx(run) else skirmishCtx(m);
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    if (run_) |run|
        try armada.script.snapshot.writeMission(&jw, ctx, &m.world, &run.mission, run.game)
    else {
        try jw.objectField("world");
        try armada.jsonsave.write(&jw, ctx, m.world);
    }
    var arena_state = std.heap.ArenaAllocator.init(state.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var v: ViewSave = .{
        .camera = state.camera,
        .overview_height = state.overview.height,
        .explored = state.minimap.explored,
        .ghosts = m.ghosts.items,
        .ship_filter = state.minimap.ship_filter,
        .station_filter = state.minimap.station_filter,
        .stardate = m.stardate,
        .show_objectives = state.show_objectives,
    };
    if (run_) |run| {
        v.shot_time = run.shot_time;
        v.shot_serial = run.shot_serial;
        v.saved_camera = run.saved_camera;
        v.objectives_shown = run.objectives_shown;
        v.objectives_calls_seen = run.objectives_calls_seen;
        v.start_objectives_done = run.start_objectives_done;
        v.outcome_tick = run.outcome_tick;
    }
    const sel = try a.alloc(u32, m.selection.items.len);
    for (m.selection.items, sel) |i, *id| id.* = @intCast(m.placed.items[i].entity + 1);
    v.selection = sel;
    for (&v.groups, m.groups) |*vg, mg| for (vg, mg) |*dst, g| {
        dst.* = g.items;
    };
    try jw.objectField("view");
    try armada.jsonsave.write(&jw, ctx, v);
    try jw.endObject();
    try w.writeByte('\n');
}

/// Fills the just-started mission from `bytes` (saveState's output).
pub fn loadState(m: *MapState, bytes: []const u8) !void {
    const run_ = state.mission;
    if (run_ == null and state.skirmish == null) return error.NoMission;
    const ctx = if (run_) |run| snapshotCtx(run) else skirmishCtx(m);
    var tree_arena = std.heap.ArenaAllocator.init(state.gpa);
    defer tree_arena.deinit();
    const body = try armada.savefile.readBody(tree_arena.allocator(), bytes, link.load_version);
    if (body != .object) return error.BadSave;
    if (run_) |run|
        try armada.script.snapshot.readMission(body, ctx, &m.world, &run.mission, run.game)
    else
        try armada.jsonsave.readInto(body.object.get("world") orelse return error.BadSave, ctx, &m.world);
    var v: ViewSave = .{};
    try armada.jsonsave.readInto(body.object.get("view") orelse return error.BadSave, ctx, &v);
    // Objects made since the map loaded get their models; everything
    // starts where it is (no interpolation from the map's places).
    syncSpawned(m);
    for (m.prev.items, m.world.entities.items) |*p, e| p.* = .{ .position = e.position, .heading = e.heading, .pitch = e.pitch };
    savePoses(m);
    state.camera = v.camera;
    state.overview.height = v.overview_height;
    state.minimap.explored = v.explored;
    state.minimap.ship_filter = v.ship_filter;
    state.minimap.station_filter = v.station_filter;
    m.ghosts.clearRetainingCapacity();
    try m.ghosts.appendSlice(state.gpa, v.ghosts);
    m.stardate = v.stardate;
    state.show_objectives = v.show_objectives;
    if (run_) |run| {
        run.shot_time = v.shot_time;
        run.shot_serial = v.shot_serial;
        run.saved_camera = v.saved_camera;
        run.objectives_shown = v.objectives_shown;
        run.objectives_calls_seen = v.objectives_calls_seen;
        run.start_objectives_done = v.start_objectives_done;
        run.outcome_tick = v.outcome_tick;
    }
    m.selection.clearRetainingCapacity();
    for (v.selection) |id| if (placedIndexOf(m, id)) |i| {
        try m.selection.append(state.gpa, i);
    };
    for (&m.groups, v.groups) |*mg, vg| for (mg, vg) |*g, ids| {
        g.clearRetainingCapacity();
        try g.appendSlice(state.gpa, ids);
    };
    applySettings();
}
