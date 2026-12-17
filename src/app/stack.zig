//! The shell's open screens, newest on top: opening one pushes it,
//! closing one pops back to what was under it (the single player menu
//! under Load Game, the in-game menu under its log or tech tree). Input
//! and drawing go to the top screen; with none open, the main menu (or a
//! full-screen video) shows. The screens share one interface
//! (frontend/screen.zig).

const std = @import("std");
const ui = @import("render").ui;
const screen = @import("../frontend/screen.zig");
const Credits = @import("../frontend/credits.zig").Credits;
const Options = @import("../frontend/options.zig").Options;
const Single = @import("../frontend/single.zig").Single;
const AdLog = @import("../frontend/adlog.zig").AdLog;
const TechTree = @import("../frontend/techtree.zig").TechTree;
const SaveLoad = @import("../frontend/saveload.zig").SaveLoad;
const GameSetup = @import("../frontend/setup.zig").GameSetup;
const state = &@import("state.zig").state;

pub const Screen = union(enum) {
    credits: *Credits,
    options: *Options,
    single: *Single,
    adlog: *AdLog,
    techtree: *TechTree,
    saveload: *SaveLoad,
    /// state.game_setup: kept while opensa2 runs, so a game ends back on
    /// the same setup; closing it does not free it.
    setup: *GameSetup,
};

pub const Kind = std.meta.Tag(Screen);

pub const max = 8;

pub fn top() ?Screen {
    return if (state.depth == 0) null else state.stack[state.depth - 1];
}

/// Opens `s` over the others.
pub fn push(s: Screen) void {
    if (state.depth == max) return free(s);
    state.stack[state.depth] = s;
    state.depth += 1;
    state.hover = null;
    state.message = "";
}

/// The topmost open screen of `kind`.
pub fn get(comptime kind: Kind) ?@FieldType(Screen, @tagName(kind)) {
    var i = state.depth;
    while (i > 0) {
        i -= 1;
        if (state.stack[i] == kind) return @field(state.stack[i], @tagName(kind));
    }
    return null;
}

pub fn isOpen(kind: Kind) bool {
    for (state.stack[0..state.depth]) |s| if (s == kind) return true;
    return false;
}

/// Closes the topmost screen of `kind` and any over it.
pub fn close(kind: Kind) void {
    if (!isOpen(kind)) return;
    while (top()) |s| {
        state.depth -= 1;
        free(s);
        if (s == kind) return;
    }
}

/// Closes every screen.
pub fn clear() void {
    while (top()) |s| {
        state.depth -= 1;
        free(s);
    }
}

fn free(s: Screen) void {
    switch (s) {
        .setup => {},
        inline else => |p| {
            p.deinit();
            state.gpa.destroy(p);
        },
    }
}

// ------------------------------------------------------------ the top screen

pub fn draw(u: *const ui.Ui, f: screen.Frame) void {
    switch (top() orelse return) {
        inline else => |p| p.draw(u, f),
    }
}

pub fn mouseMove(x: f32, y: f32) void {
    switch (top() orelse return) {
        inline else => |p| if (@hasDecl(@TypeOf(p.*), "mouseMove")) p.mouseMove(x, y),
    }
}

pub fn mouseDown(x: f32, y: f32) void {
    switch (top() orelse return) {
        inline else => |p| if (@hasDecl(@TypeOf(p.*), "mouseDown")) p.mouseDown(x, y),
    }
}

pub fn wheel(dx: f32, dy: f32) void {
    switch (top() orelse return) {
        inline else => |p| if (@hasDecl(@TypeOf(p.*), "wheel")) p.wheel(dx, dy),
    }
}

pub fn char(c: u32) void {
    switch (top() orelse return) {
        inline else => |p| if (@hasDecl(@TypeOf(p.*), "char")) p.char(c),
    }
}

/// The top screen's result for the left button going up, passed to
/// `handle` (screens.zig acts on each screen's results).
pub fn mouseUp(x: f32, y: f32, handle: anytype) void {
    switch (top() orelse return) {
        inline else => |p| if (@hasDecl(@TypeOf(p.*), "mouseUp")) handle(p.mouseUp(x, y)),
    }
}

pub fn keyDown(k: screen.Key, handle: anytype) void {
    switch (top() orelse return) {
        inline else => |p| if (@hasDecl(@TypeOf(p.*), "keyDown")) handle(p.keyDown(k)),
    }
}
