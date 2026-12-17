//! opensa2's own folder for what the player changes: progress, settings
//! and (later) saved games. The game's install is only read; its own
//! progress is copied once, the first time there is none of ours.
//!
//! - Windows: %APPDATA%\opensa2
//! - elsewhere: $XDG_DATA_HOME/opensa2, else ~/.local/share/opensa2
//!
//! Armada II writes save\shell.set inside its install. Under Program
//! Files Windows redirects that write for old programs to
//! %LOCALAPPDATA%\VirtualStore\<install path without the drive>, so the
//! import looks there first.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

pub const progress_file = "shell.set";
pub const install_progress = "save/shell.set";

/// The folder for `os` from the environment, or null if it cannot be
/// worked out.
pub fn folderPath(arena: Allocator, environ: *const Environ.Map, os: std.Target.Os.Tag) !?[]const u8 {
    if (os == .windows) {
        const app = environ.get("APPDATA") orelse return null;
        return try std.fmt.allocPrint(arena, "{s}\\opensa2", .{app});
    }
    if (environ.get("XDG_DATA_HOME")) |xdg| if (xdg.len > 0) return try std.fmt.allocPrint(arena, "{s}/opensa2", .{xdg});
    const home = environ.get("HOME") orelse return null;
    return try std.fmt.allocPrint(arena, "{s}/.local/share/opensa2", .{home});
}

/// Where Windows puts an old program's writes to `install_path` (an
/// absolute path such as C:\Program Files (x86)\GOG Galaxy\...).
pub fn virtualStorePath(arena: Allocator, environ: *const Environ.Map, install_path: []const u8, sub_path: []const u8) !?[]const u8 {
    const local = environ.get("LOCALAPPDATA") orelse return null;
    // Drop the drive ("C:\").
    if (install_path.len < 3 or install_path[1] != ':') return null;
    const rest = std.mem.trimStart(u8, install_path[2..], "\\/");
    return try std.fmt.allocPrint(arena, "{s}\\VirtualStore\\{s}\\{s}", .{ local, rest, sub_path });
}

pub const UserData = struct {
    /// Null when the folder could not be found or made: nothing is kept.
    dir: ?Io.Dir = null,
    path: []const u8 = "",

    pub fn open(io: Io, arena: Allocator, environ: *const Environ.Map) UserData {
        const path = (folderPath(arena, environ, builtin.os.tag) catch null) orelse {
            std.debug.print("opensa2: no folder for settings and progress (APPDATA / HOME unset)\n", .{});
            return .{};
        };
        const dir = Io.Dir.cwd().createDirPathOpen(io, path, .{}) catch |err| {
            std.debug.print("opensa2: cannot use {s} ({t})\n", .{ path, err });
            return .{ .path = path };
        };
        return .{ .dir = dir, .path = path };
    }

    pub fn close(self: *UserData, io: Io) void {
        if (self.dir) |d| d.close(io);
        self.dir = null;
    }

    pub fn read(self: *const UserData, io: Io, arena: Allocator, name: []const u8, limit: usize) ?[]u8 {
        const d = self.dir orelse return null;
        return d.readFileAlloc(io, name, arena, .limited(limit)) catch null;
    }

    pub fn write(self: *const UserData, io: Io, name: []const u8, data: []const u8) !void {
        const d = self.dir orelse return error.NoUserFolder;
        try d.writeFile(io, .{ .sub_path = name, .data = data });
    }

    /// Our shell.set; the first time, a copy of the game's (VirtualStore
    /// first, then the install), which is kept as ours from then on.
    /// Empty when there is none anywhere.
    pub fn progress(self: *const UserData, io: Io, arena: Allocator, environ: *const Environ.Map, install_dir: Io.Dir, install_path: []const u8) []const u8 {
        if (self.read(io, arena, progress_file, 4096)) |bytes| return bytes;
        const imported = blk: {
            if (builtin.os.tag == .windows) {
                if (virtualStorePath(arena, environ, install_path, "save\\shell.set") catch null) |vs| {
                    if (Io.Dir.cwd().readFileAlloc(io, vs, arena, .limited(4096))) |b| {
                        std.debug.print("opensa2: progress imported from {s}\n", .{vs});
                        break :blk b;
                    } else |_| {}
                }
            }
            if (install_dir.readFileAlloc(io, install_progress, arena, .limited(4096))) |b| {
                std.debug.print("opensa2: progress imported from the game's {s}\n", .{install_progress});
                break :blk b;
            } else |_| {}
            return "";
        };
        self.write(io, progress_file, imported) catch |err|
            std.debug.print("opensa2: cannot keep imported progress ({t})\n", .{err});
        return imported;
    }
};

test folderPath {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("APPDATA", "C:\\Users\\Ann\\AppData\\Roaming");
    try env.put("HOME", "/home/ann");
    try std.testing.expectEqualStrings("C:\\Users\\Ann\\AppData\\Roaming\\opensa2", (try folderPath(a, &env, .windows)).?);
    try std.testing.expectEqualStrings("/home/ann/.local/share/opensa2", (try folderPath(a, &env, .linux)).?);
    try env.put("XDG_DATA_HOME", "/data");
    try std.testing.expectEqualStrings("/data/opensa2", (try folderPath(a, &env, .linux)).?);
    try env.put("LOCALAPPDATA", "C:\\Users\\Ann\\AppData\\Local");
    try std.testing.expectEqualStrings(
        "C:\\Users\\Ann\\AppData\\Local\\VirtualStore\\Program Files (x86)\\Game\\save\\shell.set",
        (try virtualStorePath(a, &env, "C:\\Program Files (x86)\\Game", "save\\shell.set")).?,
    );
}
