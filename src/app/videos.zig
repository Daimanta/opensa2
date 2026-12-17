//! Full-screen videos (animations/*.bik): the logos and intro at start
//! and Replay Intro; a click or key skips one, then the menu comes back.

const std = @import("std");
const sokol = @import("sokol");
const sapp = sokol.app;
const armada = @import("armada");
const render = @import("render");
const ui = render.ui;
const app = @import("app.zig");
const menu = @import("menu.zig");
const state = &@import("state.zig").state;
const enterMenu = menu.enterMenu;

/// Plays full-screen videos from animations/ one after the other, then
/// returns to the menu.
pub fn playVideos(names: []const []const u8) void {
    if (state.bink_tables == null) return;
    for (names, 0..) |n, k| state.queue[k] = n;
    state.queue_len = names.len;
    state.queue_at = 0;
    state.base = .movie;
    if (state.audio) |*a| a.music = null;
    nextVideo();
}

/// Ends the current video and opens the next one (or goes to the menu).
pub fn nextVideo() void {
    if (state.video) |*v| v.deinit();
    state.video = null;
    while (state.queue_at < state.queue_len) {
        const name = state.queue[state.queue_at];
        state.queue_at += 1;
        var dir = armada.files.openDir(state.io, state.install_dir, "animations") catch break;
        defer dir.close(state.io);
        const bytes = armada.files.read(state.io, dir, state.gpa, name, .limited(256 << 20)) catch {
            std.debug.print("opensa2: missing animations/{s}\n", .{name});
            continue;
        };
        state.video = render.movie.Movie.open(state.gpa, state.bink_tables.?, bytes, "video") catch |err| {
            std.debug.print("opensa2: cannot play {s} ({t})\n", .{ name, err });
            state.gpa.free(bytes);
            continue;
        };
        if (state.audio) |*a| state.video.?.playSound(state.bink_tables.?, a) catch |err|
            std.debug.print("opensa2: no sound for {s} ({t})\n", .{ name, err });
        return;
    }
    enterMenu();
}

/// One frame of a full-screen video, scaled to the 800x600 screen.
pub fn drawVideo() void {
    const v = &(state.video orelse return nextVideo());
    v.advance(sapp.frameDuration(), false);
    if (v.finished) return nextVideo();
    v.upload();
    state.ui.draw(&v.texture, .{ .x = 0, .y = 0, .w = 800, .h = 600 }, .{ .x = 0, .y = 0, .w = v.texture.width, .h = v.texture.height }, .{ 1, 1, 1, 1 });
}
