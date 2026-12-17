//! Missions and instant action games, which run in the play module inside this
//! window: starting, restarting and ending them, the in-game menu, and
//! campaign progress.

const std = @import("std");
const armada = @import("armada");
const options_mod = @import("../frontend/options.zig");
const Options = options_mod.Options;
const play = @import("play");
const setup_mod = @import("../frontend/setup.zig");
const GameSetup = setup_mod.GameSetup;
const app = @import("app.zig");
const screens = @import("screens.zig");
const stack = @import("stack.zig");
const state = &@import("state.zig").state;
const restartSound = app.restartSound;
const openSingle = screens.openSingle;
const openAdLog = screens.openAdLog;

/// A mission is on screen (not the in-game menu or a log over it).
pub fn inMission() bool {
    return state.mission_arena != null and state.depth == 0;
}

/// Runs mission `name` (an mshell.set name such as a2_fed01.bzn) in the play
/// module, in this window. The shell's sound stops (play starts its own); when
/// the mission ends (Escape) the single player menu comes back.
pub fn startMission(name: []const u8) void {
    // mshell.set names the mission's map file ("a2_fed01.bzn"); the
    // mission is its stem.
    const base = if (std.ascii.endsWithIgnoreCase(name, ".bzn")) name[0 .. name.len - 4] else name;
    var buf: [64]u8 = undefined;
    const stem = buf[0..@min(base.len, buf.len)];
    @memcpy(stem, base[0..stem.len]);
    state.skirmish = false;
    if (!launch(name, .{ .mission = stem })) {
        openSingle();
        state.message = "Could not start the mission (see the console)";
    }
}

/// Runs the instant action game set up on the setup screen (state.game_setup)
/// in this window; when it ends, the setup screen comes back.
pub fn startSkirmish() void {
    state.campaign_mission = null;
    state.skirmish = true;
    state.message = "";
    const gs = state.game_setup orelse return;
    if (gs.playerCount() < 2) {
        state.message = "Instant action needs at least one more player";
        return;
    }
    if (!launch(gs.mapName(), .skirmish)) {
        _ = screens.showSetup();
        state.message = "Could not start the game (see the console)";
    }
}

/// Starts a mission or skirmish in the play module, in this window: the
/// shell's sound stops (play starts its own). `name` is kept for Restart and
/// saving (the mission's mshell.set name, or the skirmish's map file).
pub fn launch(name: []const u8, what: union(enum) { mission: []const u8, skirmish }) bool {
    if (name.ptr != state.mission_name_buf[0..].ptr) {
        const n = @min(name.len, state.mission_name_buf.len);
        @memcpy(state.mission_name_buf[0..n], name[0..n]);
        state.mission_name = state.mission_name_buf[0..n];
    }
    // The game replaces the shell's screens (the setup screen is kept for
    // its return).
    stack.clear();
    if (state.audio) |*a| a.deinit();
    state.audio = null;
    state.mission_arena = std.heap.ArenaAllocator.init(state.gpa);
    const arena = state.mission_arena.?.allocator();
    var opts: play.Options = .{
        .data_path = state.install_path,
        .embedded = true,
        .settings = state.settings,
        .player_name = armada.campaign.playerName(state.progress_file),
    };
    // A saved game to continue (saves.loadGame), once.
    if (state.pending_load) |body| opts.load = .{ .body = body, .version = state.pending_version };
    state.pending_load = null;
    // Instant action plays at the setup's game speed.
    if (what == .skirmish) opts.settings.game_speed = state.game_setup.?.config.game_speed;
    switch (what) {
        .mission => |stem| opts.mission_stem = arena.dupe(u8, stem) catch stem,
        .skirmish => {
            const gs = state.game_setup.?;
            const players = arena.alloc(armada.sim.skirmish.Player, gs.playerCount()) catch return false;
            var starts: [setup_mod.slots]u8 = undefined;
            gs.starts(starts[0..players.len]);
            var n: usize = 0;
            var name_buf: [96]u8 = undefined;
            for (gs.config.slots, 0..) |sl, i| if (sl.kind != .empty) {
                // Same team, allies; an observer is on its own.
                const side: u8 = if (sl.team < setup_mod.observer) sl.team + 1 else @intCast(10 + i);
                players[n] = .{ .race = arena.dupe(u8, gs.raceOf(i)) catch return false, .name = arena.dupe(u8, gs.playerName(i, &name_buf)) catch return false, .side = side, .colour = sl.colour, .start = starts[n], .difficulty = sl.kind.difficulty(), .style = if (sl.kind.opensa2()) .opensa2 else .original };
                n += 1;
            };
            const c = gs.config;
            opts.skirmish = .{
                .players = players,
                .resource_mode = @fromBackingInt(@intCast(@min(c.resources, 2))),
                // The AI handicap sliders: 0..20, x 0.1 (Hard .. Easy).
                .ai_cost = @as(f32, @floatFromInt(c.ai_cost)) * 0.1,
                .ai_build = @as(f32, @floatFromInt(c.ai_build)) * 0.1,
                .warp = c.warp,
                // shroud_fog_<shroud>_<fog>: on_on, off_on, on_off, off_off.
                .shroud = c.shroud % 2 == 0,
                .fog = c.shroud < 2,
                // The Advanced window's sliders: position × 0.05.
                .damage = @as(f32, @floatFromInt(c.damage)) * 0.05,
                .ship_build_time = @as(f32, @floatFromInt(c.build_time)) * 0.05,
                .unit_cost = @as(f32, @floatFromInt(c.unit_cost)) * 0.05,
                .officer_limit = gs.officerLimit(),
                .tech_level = c.tech,
                // GameSetup::getPeaceTime: none, 5 or 10 minutes.
                .peace = @as(f32, @floatFromInt(@min(c.peace, 2))) * 300,
                .ferengi = c.ferengi,
                .infinite_resources = c.infinite_resources,
                .auto_special = c.auto_special,
                .mothers_move = c.mothers_move,
                .instant_trade = c.instant_trade,
                .depth = c.depth,
                .give_units = c.give_units,
                .trek_physics = c.trek_physics,
            };
            opts.initial = arena.dupe(u8, state.mission_name) catch return false;
        },
    }
    play.setup(state.io, state.gpa, arena, state.environ_map, opts) catch |err| {
        std.debug.print("opensa2: cannot start {s} ({t})\n", .{ name, err });
        state.mission_arena.?.deinit();
        state.mission_arena = null;
        restartSound();
        return false;
    };
    play.onInit();
    // Instant action plays at the setup's game speed (in opts.settings).
    if (what == .skirmish) play.applySettings();
    return true;
}

/// Back from a mission. A won campaign mission may move the player on
/// (Progress.finish), which is saved; then, as in the game, the next
/// mission starts at once, or the single player menu comes back.
/// `aborted`: Abort Mission in the in-game menu (no winner, no progress).
pub fn endMission(aborted: bool) void {
    const result = play.result();
    // The Admiral's Log follows every game the script ended
    // (Program::GameDoOne → do_admirals_log), won or lost, and an
    // aborted one.
    var report_arena = std.heap.ArenaAllocator.init(state.gpa);
    defer report_arena.deinit();
    const report = if (result != null or aborted) play.report(report_arena.allocator()) else null;
    play.onCleanup();
    if (state.mission_arena) |*a| a.deinit();
    state.mission_arena = null;
    const next: armada.campaign.Progress.Next = if (state.campaign_mission) |p| blk: {
        // Only a mission the script ended counts; leaving with Escape does not.
        const won = result orelse break :blk .shell;
        const n = state.progress.finish(p.campaign, p.index, state.missions[@backingInt(p.campaign)].len, won);
        saveProgress();
        break :blk n;
    } else .shell;
    restartSound();
    if (report) |r| {
        if (openAdLog(r)) {
            state.after_adlog = next;
            return;
        }
    }
    continueAfter(next);
}

/// Restart Mission: the same mission from the start, no log, no progress.
pub fn restartMission() void {
    play.onCleanup();
    if (state.mission_arena) |*a| a.deinit();
    state.mission_arena = null;
    if (state.skirmish) startSkirmish() else startMission(state.mission_name);
}

/// The next mission at once, or the single player menu.
pub fn continueAfter(next: armada.campaign.Progress.Next) void {
    switch (next) {
        .mission => |k| {
            const c = state.campaign_mission.?.campaign;
            state.campaign_mission = .{ .campaign = c, .index = k };
            startMission(state.missions[@backingInt(c)][k]);
        },
        .shell => {
            state.campaign_mission = null;
            if (state.audio == null) restartSound();
            if (state.skirmish) {
                // Instant action goes back to its setup screen.
                state.skirmish = false;
                _ = screens.showSetup();
            } else openSingle();
        },
    }
}

/// Writes the progress to opensa2's shell.set (never the game's).
pub fn saveProgress() void {
    var arena = std.heap.ArenaAllocator.init(state.gpa);
    defer arena.deinit();
    const bytes = state.progress.serialize(arena.allocator(), state.progress_file) catch return;
    state.user.write(state.io, armada.userdata.progress_file, bytes) catch |err| {
        std.debug.print("opensa2: cannot save progress in {s} ({t})\n", .{ state.user.path, err });
        return;
    };
    // What was written is the base for the next save.
    const n = @min(bytes.len, state.progress_buf.len);
    @memcpy(state.progress_buf[0..n], bytes[0..n]);
    state.progress_file = state.progress_buf[0..n];
}

/// Escape in a mission: the in-game Options menu. The mission waits (no
/// frames) until Return to Game.
pub fn openInGameMenu() void {
    play.showSystemCursor();
    const o = state.gpa.create(Options) catch return;
    o.init(state.gpa, state.io, state.install_dir, &state.user, play.audio()) catch |err| {
        state.gpa.destroy(o);
        std.debug.print("opensa2: cannot open the options ({t})\n", .{err});
        return;
    };
    o.settings = state.settings;
    o.can_save = play.canSave();
    o.openInGame();
    stack.push(.{ .options = o });
}
