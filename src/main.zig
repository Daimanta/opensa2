//! opensa2: the game executable. This file only reads the command line;
//! the game itself (the shell's screens, missions in the play module, saves) is in
//! src/app/ (app.zig to start with). Nothing imports this file.
//!
//!   opensa2 [--data <install>] [--no-intro]
//!
//! All artwork is read from the user's Armada II install at run time.

const std = @import("std");
const startup = @import("app/startup.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var data_path: ?[]const u8 = null;
    var no_intro = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--data") and i + 1 < args.len) {
            i += 1;
            data_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--no-intro")) {
            no_intro = true;
        } else {
            std.debug.print("usage: opensa2 [--data <install>] [--no-intro]\n", .{});
            return;
        }
    }
    try startup.start(init, data_path, no_intro);
}
