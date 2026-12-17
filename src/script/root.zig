//! Mission scripts: the campaign's original DLLs, hosted natively in a
//! 32-bit x86 Windows build (docs/re/mission-scripts.md).

pub const loader = @import("loader.zig");
pub const host = @import("host.zig");
pub const interface = @import("interface.zig");
pub const rules = @import("rules.zig");
pub const game = @import("game.zig");
pub const strings = @import("strings.zig");
pub const assets = @import("assets.zig");
pub const x86 = @import("x86.zig");
pub const emu = @import("emu.zig");
pub const snapshot = @import("snapshot.zig");

test {
    _ = loader;
    _ = host;
    _ = interface;
    _ = rules;
    _ = game;
    _ = strings;
    _ = assets;
    _ = x86;
    _ = emu;
    _ = snapshot;
}
