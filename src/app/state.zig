//! What the shell keeps while opensa2 runs: the screens that are open,
//! the player's settings and progress, the running mission. One instance,
//! `state`, filled by startup.zig.

const std = @import("std");
const sokol = @import("sokol");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const armada = @import("armada");
const render = @import("render");
const ui = render.ui;
const play = @import("play");
const setup_mod = @import("../frontend/setup.zig");
const GameSetup = setup_mod.GameSetup;
const menu = @import("menu.zig");
const stack_mod = @import("stack.zig");
const Action = menu.Action;
const buttons = menu.buttons;

pub const State = struct {
    io: Io,
    gpa: Allocator,
    main_dir: Io.Dir,
    ui: ui.Ui = undefined,
    background: ?ui.Texture = null,
    highlights: [buttons.len]?ui.Texture = @splat(null),
    install_dir: Io.Dir = undefined,
    /// Bink tables from the user's binkw32.dll (null: no videos).
    bink_tables: ?*armada.bink_tables.Tables = null,
    movies: [buttons.len]?render.movie.Movie = @splat(null),
    playing: [buttons.len]bool = @splat(false),
    /// The flare across the background (MainBk_flare.bik at (0, 210)):
    /// played once every 8.5 seconds.
    flare: ?render.movie.Movie = null,
    flare_wait: f64 = 0,
    flare_on: bool = false,
    mouse: [2]f32 = .{ -1, -1 },
    hover: ?usize = null,
    pressed: ?usize = null,
    /// Under the screens: the main menu, or full-screen videos playing.
    base: enum { menu, movie } = .menu,
    /// The open screens (stack.zig), `depth` of them, the last on top.
    stack: [stack_mod.max]stack_mod.Screen = undefined,
    depth: usize = 0,
    message: []const u8 = "",
    message_buf: [160]u8 = undefined,
    /// A saved game being loaded: the file, kept until the game has used
    /// it; its body (after the header) and format version go to the next
    /// game started (mission.launch).
    load_bytes: ?[]u8 = null,
    pending_load: ?[]const u8 = null,
    pending_version: u32 = armada.savefile.version,
    /// What comes after the Admiral's Log at a mission's end.
    after_adlog: armada.campaign.Progress.Next = .shell,
    /// The player's settings (save/opensa2.cfg).
    settings: armada.settings.Settings = .{},
    /// Full-screen videos still to play (animations/), then the menu.
    queue: [4][]const u8 = undefined,
    queue_len: usize = 0,
    queue_at: usize = 0,
    video: ?render.movie.Movie = null,
    audio: ?render.audio.Audio = null,
    no_intro: bool = false,
    install_path: []const u8 = "",
    environ_map: *const std.process.Environ.Map = undefined,
    /// opensa2's own folder: settings and progress (never the install).
    user: armada.userdata.UserData = .{},
    /// Campaign progress and the shell.set it was read from (kept whole
    /// so that saving changes only the progress bytes).
    progress: armada.campaign.Progress = .{},
    progress_file: []const u8 = "",
    progress_buf: [1024]u8 = undefined,
    /// Each campaign's missions (mshell.set).
    missions: [4][]const []const u8 = @splat(&.{}),
    /// The mission running (its mshell.set name), for Restart Mission.
    mission_name_buf: [64]u8 = undefined,
    mission_name: []const u8 = "",
    /// The game running is an instant action skirmish (state.game_setup), not
    /// a mission.
    skirmish: bool = false,
    /// The campaign mission being played.
    campaign_mission: ?struct { campaign: armada.campaign.Campaign, index: usize } = null,
    /// A mission running in the play module (inside this window), with the arena
    /// its setup lives in.
    mission_arena: ?std.heap.ArenaAllocator = null,
    /// Multiplayer maps (mpNN*.bzn; NN = player count).
    maps: []const []const u8 = &.{},
    /// The Instant Action setup screen; kept while opensa2 runs, so a
    /// game ends back on the same setup.
    game_setup: ?*GameSetup = null,
    white: ui.Texture = undefined,
    /// Small text (the version in the main menu).
    small_text: sokol.debugtext.Context = .{},
};

pub var state: State = undefined;
