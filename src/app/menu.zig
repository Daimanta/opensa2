//! The main menu: its buttons and their Bink videos, the flare across the
//! background, and what each button opens.

const std = @import("std");
const build_options = @import("build_options");
const sokol = @import("sokol");
const sapp = sokol.app;
const armada = @import("armada");
const render = @import("render");
const ui = render.ui;
const app = @import("app.zig");
const screens = @import("screens.zig");
const videos = @import("videos.zig");
const state = &@import("state.zig").state;
const playVideos = videos.playVideos;
const openCredits = screens.openCredits;
const openSingle = screens.openSingle;
const openOptions = screens.openOptions;

pub const Action = enum { single_player, instant_action, multiplayer, options, exit, replay_intro, credits };

pub const Button = struct {
    action: Action,
    /// Hit area on the 800x600 screen.
    area: ui.Rect,
    /// Highlight image (bitmaps/main), drawn at the panel position.
    highlight: ?[]const u8 = null,
    /// Bink video played while the mouse is over the button (the game's
    /// AnimButton: drawn over its area, played once and held on its last
    /// frame; rewound on leaving).
    movie: ?[]const u8 = null,
};

/// The four small buttons share one panel; each has a highlight image of
/// the whole panel. Position found by matching multibuttonback.bmp
/// against mainbkgr.bmp.
pub const panel_x = 454;

pub const panel_y = 382;

pub const panel: ui.Rect = .{ .x = panel_x, .y = panel_y, .w = 330, .h = 210 };

pub const buttons = [_]Button{
    // Areas of the game's AnimButtons (MainMenuDlgProc).
    .{ .action = .single_player, .area = .{ .x = 14, .y = 31, .w = 320, .h = 168 }, .movie = "singleplayer.bik" },
    .{ .action = .instant_action, .area = .{ .x = 480, .y = 0, .w = 320, .h = 200 }, .movie = "InstantAction.bik" },
    .{ .action = .multiplayer, .area = .{ .x = 50, .y = 385, .w = 220, .h = 210 }, .movie = "multiplayer.bik" },
    .{ .action = .options, .area = .{ .x = panel_x, .y = panel_y, .w = 165, .h = 105 }, .highlight = "options.bmp" },
    .{ .action = .exit, .area = .{ .x = panel_x + 165, .y = panel_y, .w = 165, .h = 105 }, .highlight = "exit.bmp" },
    .{ .action = .replay_intro, .area = .{ .x = panel_x, .y = panel_y + 105, .w = 165, .h = 105 }, .highlight = "intro.bmp" },
    .{ .action = .credits, .area = .{ .x = panel_x + 165, .y = panel_y + 105, .w = 165, .h = 105 }, .highlight = "credits.bmp" },
};

/// The menu's Bink videos, decoded with our decoder and the tables of the
/// user's binkw32.dll. Without them the menu stays still.
pub fn loadMovies() void {
    const dll = state.install_dir.readFileAlloc(state.io, "binkw32.dll", state.gpa, .limited(4 << 20)) catch {
        std.debug.print("opensa2: no binkw32.dll; menu videos off\n", .{});
        return;
    };
    defer state.gpa.free(dll);
    const tables = state.gpa.create(armada.bink_tables.Tables) catch return;
    var arena = std.heap.ArenaAllocator.init(state.gpa);
    defer arena.deinit();
    tables.* = armada.bink_tables.load(arena.allocator(), dll) catch |err| {
        std.debug.print("opensa2: binkw32.dll not usable ({t}); menu videos off\n", .{err});
        state.gpa.destroy(tables);
        return;
    };
    state.bink_tables = tables;
    for (buttons, 0..) |b, i| if (b.movie) |name| {
        state.movies[i] = openMovie(name);
    };
    state.flare = openMovie("MainBk_flare.bik");
}

pub fn openMovie(name: []const u8) ?render.movie.Movie {
    // The file stays loaded while the movie plays.
    const bytes = armada.files.read(state.io, state.main_dir, state.gpa, name, .limited(16 << 20)) catch {
        std.debug.print("opensa2: missing bitmaps/main/{s}\n", .{name});
        return null;
    };
    return render.movie.Movie.open(state.gpa, state.bink_tables.?, bytes, "shell-movie") catch |err| {
        std.debug.print("opensa2: cannot play {s} ({t})\n", .{ name, err });
        state.gpa.free(bytes);
        return null;
    };
}

/// Hovered buttons play once and hold their last frame; others rewind. The flare plays once
/// every 8.5 s (the game's second timer, 0x2134 ms).
pub fn updateMovies(dt: f64) void {
    for (&state.movies, 0..) |*slot, i| if (slot.*) |*m| {
        const over = state.hover == i and onMenu();
        if (over) {
            m.advance(dt, false);
            state.playing[i] = true;
        } else if (state.playing[i]) {
            m.rewind();
            state.playing[i] = false;
        }
    };
    if (state.flare) |*f| {
        state.flare_wait += dt;
        if (state.flare_wait >= 8.5) {
            state.flare_wait = 0;
            f.rewind();
            state.flare_on = true;
        }
        if (state.flare_on) {
            f.advance(dt, false);
            if (f.finished) state.flare_on = false;
        }
    }
}

pub fn hitTest() ?usize {
    for (buttons, 0..) |b, i| {
        if (b.area.contains(state.mouse[0], state.mouse[1])) return i;
    }
    return null;
}

pub fn activate(a: Action) void {
    state.message = switch (a) {
        .exit => {
            sapp.requestQuit();
            return;
        },
        .single_player => {
            openSingle();
            return;
        },
        .instant_action => {
            if (state.maps.len == 0) {
                state.message = "No multiplayer maps (bzn/mp*.bzn) found";
                return;
            }
            if (!screens.showSetup())
                state.message = "Instant action: cannot load the setup screen (see the console)";
            return;
        },
        .multiplayer => "Multiplayer: not implemented yet",
        .replay_intro => {
            playVideos(&.{"Intro.bik"});
            return;
        },
        .credits => {
            openCredits();
            return;
        },
        .options => {
            openOptions();
            return;
        },
    };
}

/// Shows the menu with its music: the game loops Shellsd0.wav while in
/// the shell (do_smain); it is stopped while a full-screen video plays.
pub fn enterMenu() void {
    state.base = .menu;
    if (state.audio) |*a| if (a.music == null) a.playMusic("Shellsd0.wav");
}

/// The menu: background, the flare, the button under the mouse (its
/// highlight, its video, or a brighter area without either), and the
/// version in the bottom left corner.
pub fn draw() void {
    defer drawVersion();
    updateMovies(sokol.app.frameDuration());
    if (state.background) |*bg| {
        state.ui.drawAt(bg, 0, 0);
        if (state.flare_on) if (state.flare) |*f| {
            f.upload();
            state.ui.drawAt(&f.texture, 0, 210);
        };
        if (state.hover) |i| {
            const b = buttons[i];
            const down = state.pressed == i;
            if (state.highlights[i]) |*hl| {
                state.ui.drawAt(hl, panel.x, panel.y);
                if (down) state.ui.draw(hl, b.area, .{ .x = b.area.x - panel.x, .y = b.area.y - panel.y, .w = b.area.w, .h = b.area.h }, .{ 0.8, 0.8, 0.8, 1 });
            } else if (state.movies[i]) |*m| {
                m.upload();
                state.ui.drawAt(&m.texture, b.area.x, b.area.y);
            } else {
                // No video: brighten the area instead.
                const k: f32 = if (down) 1.1 else 1.4;
                state.ui.draw(bg, b.area, b.area, .{ k, k * 0.95, k * 0.85, 1 });
            }
        }
    }
}

/// The main menu is showing: no screen over it and no video playing.
pub fn onMenu() bool {
    return state.depth == 0 and state.base == .menu;
}

/// "OpenSA2 <version> (<commit>)", small and grey at the menu's bottom
/// left, in debug text 8 pixels high per menu pixel (rounded down).
fn drawVersion() void {
    const sdtx = sokol.debugtext;
    const k = @max(1, @floor(state.ui.scale));
    const at = state.ui.toWindow(4, 600 - 12);
    sdtx.setContext(state.small_text);
    defer sdtx.setContext(sdtx.defaultContext());
    sdtx.canvas(sokol.app.widthf() / k, sokol.app.heightf() / k);
    sdtx.origin(0, 0);
    sdtx.pos(at[0] / k / 8, at[1] / k / 8);
    sdtx.font(0);
    sdtx.color3f(0.55, 0.55, 0.55);
    sdtx.print("OpenSA2 {s} ({s})", .{ build_options.version, build_options.git_hash });
    sdtx.draw();
}
