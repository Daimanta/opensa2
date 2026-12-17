//! Input: fullscreen toggling, the `-Ddebug` quicksave keys, and each
//! screen's mouse and keyboard handling; a running mission gets its
//! events itself.

const sokol = @import("sokol");
const sapp = sokol.app;
const armada = @import("armada");
const build_options = @import("build_options");
const render = @import("render");
const ui = render.ui;
const play = @import("play");
const menu = @import("menu.zig");
const mission = @import("mission.zig");
const saves = @import("saves.zig");
const screens = @import("screens.zig");
const videos = @import("videos.zig");
const stack = @import("stack.zig");
const screen = @import("../frontend/screen.zig");
const state = &@import("state.zig").state;
const panel = menu.panel;
const buttons = menu.buttons;
const hitTest = menu.hitTest;
const activate = menu.activate;
const nextVideo = videos.nextVideo;
const setupAudio = screens.setupAudio;
const inMission = mission.inMission;
const quicksave_file = saves.quicksave_file;
const saveGame = saves.saveGame;
const loadGame = saves.loadGame;

pub fn onEvent(ev: [*c]const sapp.Event) callconv(.c) void {
    // F11 or Alt+Enter: fullscreen on/off, on every screen (handled here
    // so a running mission doesn't toggle it a second time).
    // Alt+Enter (toggle_fullscreen); F11 too outside a mission, where
    // it is a build hotkey.
    if (ev.*.type == .KEY_DOWN and !ev.*.key_repeat and ((ev.*.key_code == .F11 and !inMission()) or ((ev.*.key_code == .ENTER or ev.*.key_code == .KP_ENTER) and ev.*.modifiers & sapp.modifier_alt != 0))) {
        sapp.toggleFullscreen();
        return;
    }
    // `-Ddebug` builds: Ctrl+Shift+F5 saves the running mission to
    // quick.sav, Ctrl+Shift+F9 loads it again (for testing by hand; the
    // original has no such keys, and F5 and F9 are build hotkeys).
    const dev_mods = sapp.modifier_ctrl | sapp.modifier_shift;
    if (build_options.debug and inMission() and ev.*.type == .KEY_DOWN and !ev.*.key_repeat and
        ev.*.modifiers & dev_mods == dev_mods and (ev.*.key_code == .F5 or ev.*.key_code == .F9))
    {
        if (ev.*.key_code == .F5) {
            play.devMessage(if (saveGame(quicksave_file, "Quicksave")) "quicksaved" else "quicksave failed");
        } else loadGame(quicksave_file);
        return;
    }
    if (inMission()) {
        play.onEvent(ev);
        return;
    }
    const e = ev.*;
    if (e.type == .MOUSE_MOVE) state.mouse = state.ui.toVirtual(e.mouse_x, e.mouse_y);
    if (stack.top()) |top| {
        screenEvent(top, e);
    } else if (state.base == .movie) {
        // A click or any key (not repeats of a held one) skips the video.
        if (e.type == .MOUSE_DOWN or (e.type == .KEY_DOWN and !e.key_repeat)) nextVideo();
    } else menuEvent(e);
}

/// Input for the screen on top (stack.zig): it handles its own keys and
/// buttons; what it returns is acted on in screens.zig.
fn screenEvent(top: stack.Screen, e: sapp.Event) void {
    // The setup screen plays its button sounds on the shell's audio,
    // which a game in between may have replaced.
    if (top == .setup) setupAudio();
    switch (e.type) {
        .MOUSE_MOVE => stack.mouseMove(state.mouse[0], state.mouse[1]),
        .MOUSE_SCROLL => stack.wheel(e.scroll_x, e.scroll_y),
        .MOUSE_DOWN => if (e.mouse_button == .LEFT) {
            state.message = "";
            stack.mouseDown(state.mouse[0], state.mouse[1]);
        },
        .MOUSE_UP => if (e.mouse_button == .LEFT) stack.mouseUp(state.mouse[0], state.mouse[1], screens.handle),
        .CHAR => stack.char(e.char_code),
        .KEY_DOWN => stack.keyDown(.{ .code = keyCode(e.key_code), .repeat = e.key_repeat }, screens.handle),
        else => {},
    }
}

fn keyCode(k: sapp.Keycode) screen.Key.Code {
    return switch (k) {
        .ESCAPE => .escape,
        .ENTER, .KP_ENTER => .enter,
        .SPACE => .space,
        .PAUSE => .pause,
        .BACKSPACE => .backspace,
        .UP => .up,
        .DOWN => .down,
        .LEFT => .left,
        .RIGHT => .right,
        .PAGE_UP => .page_up,
        .PAGE_DOWN => .page_down,
        else => .other,
    };
}

/// The main menu: its buttons light up and click as the game's do.
fn menuEvent(e: sapp.Event) void {
    const gain = armada.settings.Settings.gain(state.settings.button_volume);
    switch (e.type) {
        .MOUSE_MOVE => {
            const was = state.hover;
            state.hover = hitTest();
            // The panel buttons are the game's ShellButtons, which play
            // cornron.wav when the pointer moves onto them (their default
            // roll-over sound, ShellButton::SetButtonMode); the animated
            // buttons have no sound.
            if (state.hover) |h| if (was != h and buttons[h].highlight != null)
                if (state.audio) |*a| a.playTagged("cornron.wav", gain, 0, -1);
        },
        .MOUSE_LEAVE => state.hover = null,
        .MOUSE_DOWN => if (e.mouse_button == .LEFT) {
            state.pressed = state.hover;
            // Their default press sound.
            if (state.pressed) |p| if (buttons[p].highlight != null)
                if (state.audio) |*a| a.playTagged("cornrclk.wav", gain, 0, -1);
        },
        .MOUSE_UP => if (e.mouse_button == .LEFT) {
            if (state.pressed) |p| if (state.hover == p) activate(buttons[p].action);
            state.pressed = null;
        },
        .KEY_DOWN => if (e.key_code == .ESCAPE) sapp.requestQuit(),
        else => {},
    }
}
