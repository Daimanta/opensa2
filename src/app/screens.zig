//! Opening and closing the shell's screens (credits, single player,
//! options, Admiral's Log, technology tree, instant action setup) and
//! acting on what they return.

const std = @import("std");
const sokol = @import("sokol");
const sapp = sokol.app;
const armada = @import("armada");
const Credits = @import("../frontend/credits.zig").Credits;
const options_mod = @import("../frontend/options.zig");
const Options = options_mod.Options;
const single_mod = @import("../frontend/single.zig");
const play = @import("play");
const Single = single_mod.Single;
const adlog_mod = @import("../frontend/adlog.zig");
const TechTree = @import("../frontend/techtree.zig").TechTree;
const setup_mod = @import("../frontend/setup.zig");
const GameSetup = setup_mod.GameSetup;
const AdLog = adlog_mod.AdLog;
const menu = @import("menu.zig");
const mission = @import("mission.zig");
const saves = @import("saves.zig");
const stack = @import("stack.zig");
const saveload_mod = @import("../frontend/saveload.zig");
const techtree_mod = @import("../frontend/techtree.zig");
const credits_mod = @import("../frontend/credits.zig");
const state = &@import("state.zig").state;
const Action = menu.Action;
const startMission = mission.startMission;
const startSkirmish = mission.startSkirmish;
const endMission = mission.endMission;
const restartMission = mission.restartMission;
const continueAfter = mission.continueAfter;
const openSaveLoad = saves.openSaveLoad;

/// Opens the credits screen (loaded each time, freed on leaving, as the
/// game does). The menu music goes on playing.
pub fn openCredits() void {
    const c = state.gpa.create(Credits) catch return;
    c.init(state.gpa, state.io, state.install_dir) catch |err| {
        state.gpa.destroy(c);
        std.debug.print("opensa2: cannot open the credits ({t})\n", .{err});
        state.message = "Credits: cannot load (see the console)";
        return;
    };
    stack.push(.{ .credits = c });
}

pub fn openSingle() void {
    const sp = state.gpa.create(Single) catch return;
    sp.init(state.gpa, state.io, state.install_dir, state.bink_tables, state.progress, state.missions) catch |err| {
        state.gpa.destroy(sp);
        std.debug.print("opensa2: cannot open the single player menu ({t})\n", .{err});
        state.message = "Single player: cannot load (see the console)";
        return;
    };
    sp.audio = if (state.audio) |*a| a else null;
    sp.button_gain = armada.settings.Settings.gain(state.settings.button_volume);
    sp.on_progress = cheatProgress;
    stack.push(.{ .single = sp });
}

/// A shell cheat code changed the campaign progress: keep and save it.
fn cheatProgress(p: armada.campaign.Progress) void {
    state.progress = p;
    mission.saveProgress();
}

pub fn openAdLog(r: play.Report) bool {
    const l = state.gpa.create(AdLog) catch return false;
    l.init(state.gpa, state.io, state.install_dir, r) catch |err| {
        state.gpa.destroy(l);
        std.debug.print("opensa2: cannot open the Admiral's Log ({t})\n", .{err});
        return false;
    };
    l.audio = if (state.audio) |*a| a else null;
    l.user = &state.user;
    l.button_gain = armada.settings.Settings.gain(state.settings.button_volume);
    stack.push(.{ .adlog = l });
    return true;
}

/// Done in the Admiral's Log: back to the in-game menu it was opened
/// from, or after a mission on to what its end decided.
pub fn closeAdLog() void {
    stack.close(.adlog);
    if (state.mission_arena == null) continueAfter(state.after_adlog);
}

/// Technology Tree in the in-game menu (do_TechTreeWindow).
pub fn openTechTree() void {
    var text_arena = std.heap.ArenaAllocator.init(state.gpa);
    defer text_arena.deinit();
    const tree_text = play.techTreeText(text_arena.allocator());
    const t = state.gpa.create(TechTree) catch return;
    t.init(state.gpa, state.io, state.install_dir, tree_text) catch |err| {
        state.gpa.destroy(t);
        std.debug.print("opensa2: cannot open the technology tree ({t})\n", .{err});
        return;
    };
    t.audio = play.audio();
    t.button_gain = armada.settings.Settings.gain(state.settings.button_volume);
    stack.push(.{ .techtree = t });
}

pub fn openOptions() void {
    const o = state.gpa.create(Options) catch return;
    o.init(state.gpa, state.io, state.install_dir, &state.user, if (state.audio) |*a| a else null) catch |err| {
        state.gpa.destroy(o);
        std.debug.print("opensa2: cannot open the options ({t})\n", .{err});
        state.message = "Options: cannot load (see the console)";
        return;
    };
    o.settings = state.settings;
    stack.push(.{ .options = o });
}

/// Closes the options (and what is over them), keeping their settings.
pub fn closeOptions() void {
    const o = stack.get(.options) orelse return;
    state.settings = o.settings;
    // Changed in a game (the Escape menu): the mission takes them now.
    play.setSettings(state.settings);
    if (state.mission_arena != null) play.applySettings();
    stack.close(.options);
}

/// The Instant Action setup screen, made the first time.
pub fn openGameSetup() bool {
    if (state.game_setup != null) return true;
    const gs = state.gpa.create(GameSetup) catch return false;
    gs.init(state.gpa, state.io, state.install_dir, &state.user, state.maps) catch |err| {
        state.gpa.destroy(gs);
        std.debug.print("opensa2: cannot open the game setup ({t})\n", .{err});
        return false;
    };
    gs.player_name = armada.campaign.playerName(state.progress_file);
    if (gs.player_name.len == 0) gs.player_name = "Player";
    state.game_setup = gs;
    return true;
}

/// Shows the setup screen (made the first time).
pub fn showSetup() bool {
    if (!openGameSetup()) return false;
    if (!stack.isOpen(.setup)) stack.push(.{ .setup = state.game_setup.? });
    return true;
}

/// The setup screen plays its button sounds on the shell's audio.
pub fn setupAudio() void {
    const gs = state.game_setup orelse return;
    gs.audio = if (state.audio) |*a| a else null;
    gs.button_gain = armada.settings.Settings.gain(state.settings.button_volume);
}

// ------------------------------------------------------------ results

/// Acts on what the top screen returned (any screen's Result).
pub fn handle(r: anytype) void {
    const R = @TypeOf(r);
    if (comptime R == single_mod.Result) {
        singleResult(r);
    } else if (comptime R == options_mod.Result) {
        optionsResult(r);
    } else if (comptime R == saveload_mod.Result) {
        saves.saveLoadResult(r);
    } else if (comptime R == setup_mod.Result) {
        setupResult(r);
    } else if (comptime R == adlog_mod.Result) {
        if (r == .done) closeAdLog();
    } else if (comptime R == techtree_mod.Result) {
        // OK: back to the in-game menu.
        if (r == .close) stack.close(.techtree);
    } else if (comptime R == credits_mod.Result) {
        if (r == .close) stack.close(.credits);
    } else @compileError("no handler for " ++ @typeName(R));
}

fn singleResult(r: single_mod.Result) void {
    switch (r) {
        .none => {},
        .close => stack.close(.single),
        .load_game => openSaveLoad(.load),
        .mission => |m| {
            state.campaign_mission = .{ .campaign = m.campaign, .index = m.index };
            startMission(m.name);
        },
    }
}

/// What the options screen asked for.
fn optionsResult(r: options_mod.Result) void {
    switch (r) {
        .none => {},
        .close, .resume_game => closeOptions(),
        .restart => {
            closeOptions();
            restartMission();
        },
        .abort => {
            closeOptions();
            endMission(true);
        },
        .admirals_log => {
            var report_arena = std.heap.ArenaAllocator.init(state.gpa);
            defer report_arena.deinit();
            const r_ = play.report(report_arena.allocator()) orelse return;
            _ = openAdLog(r_);
        },
        .exit_windows => sapp.requestQuit(),
        .load_game => openSaveLoad(.load),
        .save_game => openSaveLoad(.save),
        .techtree => openTechTree(),
    }
}

fn setupResult(r: setup_mod.Result) void {
    switch (r) {
        .none => {},
        .back => stack.close(.setup),
        .launch => startSkirmish(),
        .load_game => openSaveLoad(.load),
    }
}
