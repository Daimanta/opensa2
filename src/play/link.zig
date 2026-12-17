//! What a running mission and its host program (the opensa2 game, or the
//! mapview tool) tell each other. Kept apart from `state`, which each
//! setup starts afresh; the host goes through root.zig's functions.

const armada = @import("armada");

pub const Link = struct {
    /// Set by a host program (the opensa2 shell) that runs the mission
    /// inside its own window: the host owns sokol-gfx and debug text, and
    /// Escape ends the mission (`finished`) instead of quitting.
    embedded: bool = false,
    finished: bool = false,
    /// Escape pressed in an embedded mission: the host opens its in-game
    /// menu and stops calling onFrame meanwhile.
    menu_requested: bool = false,
    /// How an embedded mission ended: the script's SucceedMission (true)
    /// or FailMission (false); null when left another way (Escape).
    result: ?bool = null,
    /// The player's name (shell.set); the chat prompt is "<name>: ".
    player_name: []const u8 = "Player",
    /// The player's settings (opensa2's options screens).
    settings: armada.settings.Settings = .{},
    /// A saved mission's state (after the save file's header) for the
    /// next `setup`: once the mission has started as usual, it is filled
    /// from this.
    load_state: ?[]const u8 = null,
    /// The last `load_state` could not be used (the mission was stopped).
    load_failed: bool = false,
    /// The save format version `load_state` was saved with (its body is
    /// migrated from it).
    load_version: u32 = armada.savefile.version,
};

pub var link: Link = .{};
