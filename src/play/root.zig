//! play: a map, mission or instant action game running in a window: the
//! simulation (armada.sim), the mission script, drawing, sound, the HUD
//! and input. The opensa2 game runs its missions with it, inside its own
//! window; the mapview tool runs it on its own.
//!
//! A host calls `setup` with what to run, then sokol's callbacks
//! (`onInit`, `onFrame`, `onEvent`, `onCleanup`), and asks how it went
//! with the functions below. Nothing in the module is reached otherwise.

const armada = @import("armada");
const setup_mod = @import("setup.zig");
const link = &@import("link.zig").link;

pub const Options = setup_mod.Options;
pub const setup = setup_mod.setup;
pub const onInit = setup_mod.onInit;
pub const onFrame = @import("frame.zig").onFrame;
pub const onEvent = @import("input.zig").onEvent;
pub const onCleanup = setup_mod.onCleanup;
/// Closes the install `setup` opened (a standalone host, after sokol's
/// run returns).
pub const closeInstall = setup_mod.closeInstall;

pub const Report = @import("report.zig").Report;
pub const ReportPlayer = @import("report.zig").ReportPlayer;
pub const report = @import("report.zig").report;
pub const techTreeText = @import("report.zig").techTreeText;
pub const skirmishPlayers = @import("saves.zig").skirmishPlayers;
pub const canSave = @import("saves.zig").canSave;
pub const saveState = @import("saves.zig").saveState;
pub const audio = setup_mod.audio;
pub const showSystemCursor = setup_mod.showSystemCursor;
pub const applySettings = setup_mod.applySettings;
pub const devMessage = @import("chat.zig").devMessage;

/// The mission or game has ended (embedded: Escape, or the script ended
/// it); the host cleans up with onCleanup.
pub fn finished() bool {
    return link.finished;
}

/// Escape was pressed in an embedded mission (once): the host opens its
/// in-game menu and stops calling onFrame until the player goes back.
pub fn takeMenuRequest() bool {
    const r = link.menu_requested;
    link.menu_requested = false;
    return r;
}

/// How the script ended the mission: won, lost, or null (left otherwise).
pub fn result() ?bool {
    return link.result;
}

/// The saved game given to `setup` could not be used.
pub fn loadFailed() bool {
    return link.load_failed;
}

/// The player's settings, changed in the host's options screens; a
/// running mission takes them with `applySettings`.
pub fn setSettings(s: armada.settings.Settings) void {
    link.settings = s;
}
