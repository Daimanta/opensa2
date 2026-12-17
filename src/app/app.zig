//! The opensa2 window: sokol's callbacks (start, each frame, input,
//! cleanup) and what the screens share (bitmaps from bitmaps/main, the
//! status line, the shell's sound). Each frame draws the screen that is
//! open, or hands the frame to the play module while a mission runs.

const std = @import("std");
const sokol = @import("sokol");
const sg = sokol.gfx;
const sapp = sokol.app;
const sglue = sokol.glue;
const sdtx = sokol.debugtext;
const armada = @import("armada");
const render = @import("render");
const ui = render.ui;
const options_mod = @import("../frontend/options.zig");
const play = @import("play");
const menu = @import("menu.zig");
const mission = @import("mission.zig");
const screens = @import("screens.zig");
const videos = @import("videos.zig");
const stack = @import("stack.zig");
const state = &@import("state.zig").state;
const buttons = menu.buttons;
const loadMovies = menu.loadMovies;
const enterMenu = menu.enterMenu;
const playVideos = videos.playVideos;
const drawVideo = videos.drawVideo;
const inMission = mission.inMission;
const endMission = mission.endMission;
const openInGameMenu = mission.openInGameMenu;

pub fn loadBitmap(name: []const u8) ?ui.Texture {
    const bytes = armada.files.read(state.io, state.main_dir, state.gpa, name, .limited(16 << 20)) catch {
        std.debug.print("opensa2: missing bitmaps/main/{s}\n", .{name});
        return null;
    };
    defer state.gpa.free(bytes);
    var img = armada.bmp.decode(state.gpa, bytes) catch |err| {
        std.debug.print("opensa2: cannot decode {s} ({t})\n", .{ name, err });
        return null;
    };
    defer img.deinit(state.gpa);
    return ui.makeTexture(img, "shell");
}

pub fn onInit() callconv(.c) void {
    sg.setup(render.gfxDesc());
    var fonts: [8]sdtx.FontDesc = @splat(.{});
    fonts[0] = sdtx.fontOric();
    sdtx.setup(.{ .fonts = fonts, .logger = .{ .func = render.log.func } });
    state.small_text = sdtx.makeContext(.{ .char_buf_size = 256 });
    state.ui = ui.Ui.init();
    const pixel = [_]u8{ 255, 255, 255, 255 };
    state.white = ui.makeTexture(.{ .width = 1, .height = 1, .pixels = @constCast(&pixel), .has_alpha = true }, "white");
    state.background = loadBitmap("mainbkgr.bmp");
    for (buttons, 0..) |b, i| {
        if (b.highlight) |name| state.highlights[i] = loadBitmap(name);
    }
    state.audio = render.audio.Audio.init(state.gpa, state.io, state.install_dir) catch |err| blk: {
        std.debug.print("opensa2: no sound ({t})\n", .{err});
        break :blk null;
    };
    {
        var arena = std.heap.ArenaAllocator.init(state.gpa);
        defer arena.deinit();
        state.settings = options_mod.load(state.io, &state.user, state.install_dir, arena.allocator());
    }
    options_mod.apply(state.settings, if (state.audio) |*a| a else null);
    loadMovies();
    // The game's start: three logos, then the intro.
    enterMenu();
    if (!state.no_intro) playVideos(&.{ "Activision.bik", "Paramount.bik", "MadDocSoftware.bik", "Intro.bik" });
}

pub fn onFrame() callconv(.c) void {
    if (inMission()) {
        play.onFrame();
        if (play.finished()) {
            const failed = play.loadFailed();
            endMission(false);
            if (failed) state.message = "That saved game could not be loaded";
        } else if (play.takeMenuRequest()) openInGameMenu();
        return;
    }
    const w = sapp.widthf();
    const h = sapp.heightf();
    var action: sg.PassAction = .{};
    action.colors[0] = .{ .load_action = .CLEAR, .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 1 } };
    sg.beginPass(.{ .action = action, .swapchain = sglue.swapchain() });
    state.ui.begin(w, h);
    // Over a mission (its Escape menu, log or tech tree) the mission's
    // mixer plays the screens' button sounds; it must keep mixing, or the
    // clicks pile up and all sound at once on return.
    defer if (state.audio) |*a| a.update() else if (state.mission_arena != null) if (play.audio()) |a| a.update();

    if (stack.top() != null) {
        stack.draw(&state.ui, .{ .dt = sapp.frameDuration(), .w = w, .h = h });
    } else if (state.base == .movie) {
        drawVideo();
    } else {
        menu.draw();
    }
    drawMessage(w, h);
    sdtx.draw();
    sg.endPass();
    sg.commit();
}

/// The status line (features not done yet, load errors) at the top left.
pub fn drawMessage(w: f32, h: f32) void {
    sdtx.canvas(w / 2, h / 2);
    sdtx.origin(1, 1);
    sdtx.font(0);
    sdtx.color3f(1, 0.75, 0.3);
    if (state.message.len > 0) sdtx.print("{s}\n", .{state.message});
}

pub fn onCleanup() callconv(.c) void {
    if (state.background) |t| t.deinit();
    for (state.highlights) |h| if (h) |t| t.deinit();
    for (&state.movies) |*slot| if (slot.*) |*m| m.deinit();
    if (state.flare) |*f| f.deinit();
    if (state.video) |*v| v.deinit();
    stack.clear();
    if (state.game_setup) |gs| {
        gs.deinit();
        state.gpa.destroy(gs);
        state.game_setup = null;
    }
    if (state.load_bytes) |b| state.gpa.free(b);
    state.load_bytes = null;
    if (state.mission_arena) |*a| {
        play.onCleanup();
        a.deinit();
    }
    if (state.audio) |*a| a.deinit();
    if (state.bink_tables) |t| state.gpa.destroy(t);
    state.white.deinit();
    state.ui.deinit();
    sdtx.shutdown();
    sg.shutdown();
}

pub fn restartSound() void {
    state.audio = render.audio.Audio.init(state.gpa, state.io, state.install_dir) catch null;
    options_mod.apply(state.settings, if (state.audio) |*a| a else null);
    if (state.audio) |*a| a.playMusic("Shellsd0.wav");
}
