//! mapview: show a BZN map with its objects' models and paths.
//!
//!   mapview [--data <install>] [map name]
//!
//! Each object's model is the SOD named by its ODF's `baseName`, or else the
//! SOD named after the ODF itself, unless the ODF sets `dont_load_SOD = 1`;
//! `scaleSOD` scales it. Objects without a model are
//! drawn as markers (white: neutral, coloured: teams). Asteroid fields are
//! rock models moving about their centre; model sprite nodes (lights) are
//! drawn as sprites. Paths are yellow. The
//! header's background box and starfield are drawn behind everything.
//!
//! Mouse: left-drag rotate, right-drag (or shift-drag) pan, wheel zoom.
//! Keys:  Left/Right previous/next map, M models, S sprites, P paths,
//!        K markers, B background, R reset camera, F1 help, F11 or Alt+Enter
//!        fullscreen, Esc quit.
//!
//! The simulation (src/sim) runs live: click an object to select it and
//! see its type (shift adds), right-click to order the selection there (on
//! an object: attack it), 1 selects every team-1 ship, Pause pauses. Ships
//! without physics data cannot move. Armed objects fire at enemies in range
//! by themselves; phaser beams are drawn as lines, torpedoes as short
//! streaks. Destroyed objects explode (the ODF's `fireball`: the sprites of
//! its `dbName` SOD plus a `shockwave` ring); below half health the
//! model's damage fires and smoke appear.
//!
//! The map or mission runs in the play module (src/play); this file only
//! reads the command line.

const std = @import("std");
const sokol = @import("sokol");
const sapp = sokol.app;
const armada = @import("armada");
const render = @import("render");
const play = @import("play");
const sim = armada.sim;

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("mapview: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

const usage =
    \\usage: mapview [--data <install>] [--players race:side,...] [--units minimal|standard|super] [map name]
    \\       mapview [--data <install>] --mission <mission>      e.g. a2_fed01
    \\
    \\  --mission  plays a campaign mission: its map with the mission's own scripts
    \\             (missions/<mission>S.dsl and R.drl, run in the built-in x86
    \\             interpreter). Enter continues, Space or Esc skips a cutscene.
    \\  --players  skirmish: e.g. federation:1,klingon:2 (races: federation, klingon,
    \\             romulan, borg, cardassian, species8472; same side = allies).
    \\             Player n starts at the map's Camera_n point with its race's
    \\             starting units; use a multiplayer map (mp02..., mp04..., mp08...).
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var data_path: ?[]const u8 = null;
    var initial: ?[]const u8 = null;
    var skirmish: ?sim.skirmish.Setup = null;
    var unit_set: sim.skirmish.UnitSet = .standard;
    var mission_stem: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--data") and i + 1 < args.len) {
            i += 1;
            data_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--players") and i + 1 < args.len) {
            i += 1;
            const players = sim.skirmish.parsePlayers(arena, args[i]) catch |err|
                fail("bad --players '{s}' ({t}); e.g. federation:1,klingon:2", .{ args[i], err });
            skirmish = .{ .players = players };
        } else if (std.mem.eql(u8, args[i], "--units") and i + 1 < args.len) {
            i += 1;
            unit_set = std.meta.stringToEnum(sim.skirmish.UnitSet, args[i]) orelse fail("bad --units '{s}'", .{args[i]});
        } else if (std.mem.eql(u8, args[i], "--mission") and i + 1 < args.len) {
            i += 1;
            mission_stem = args[i];
            initial = args[i];
        } else if (std.mem.eql(u8, args[i], "-h") or std.mem.eql(u8, args[i], "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        } else {
            initial = args[i];
        }
    }

    try play.setup(io, gpa, arena, init.environ_map, .{
        .data_path = data_path,
        .initial = initial,
        .skirmish = skirmish,
        .unit_set = unit_set,
        .mission_stem = mission_stem,
    });
    sapp.run(.{
        .init_cb = play.onInit,
        .frame_cb = play.onFrame,
        .event_cb = play.onEvent,
        .cleanup_cb = play.onCleanup,
        .width = 1400,
        .height = 900,
        .sample_count = 4,
        .high_dpi = true,
        .window_title = "mapview",
        .logger = .{ .func = render.log.func },
    });
    play.closeInstall(io);
}
