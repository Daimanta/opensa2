//! sokol log hook. Forwards everything to sokol's default logger except
//! known-harmless noise, which is replaced by a one-line note.

const std = @import("std");
const slog = @import("sokol").log;

var noted_d3d_debug = false;

pub fn func(
    tag: [*c]const u8,
    level: u32,
    item: u32,
    message: [*c]const u8,
    line: u32,
    file: [*c]const u8,
    user_data: ?*anyopaque,
) callconv(.c) void {
    if (message != null) {
        const msg = std.mem.span(message);
        // Debug builds ask Direct3D for its debug layer, which only exists
        // when Windows' optional "Graphics Tools" feature is installed;
        // sokol then retries without it. Not a problem.
        if (std.mem.indexOf(u8, msg, "D3D11_CREATE_DEVICE_DEBUG") != null) {
            if (!noted_d3d_debug) {
                noted_d3d_debug = true;
                std.debug.print("note: Direct3D debug layer not installed; running without it (harmless)\n", .{});
            }
            return;
        }
    }
    slog.func(tag, level, item, message, line, file, user_data);
}
