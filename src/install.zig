//! Locating the player's Armada II install.
//!
//! Resolution order:
//!   1. an explicit path (the `--data` command-line flag),
//!   2. the `OPENSA2_DATA` environment variable,
//!   3. the folder the executable is in (drop it into the game's folder),
//!   4. well-known install locations for the current OS.
//!
//! The game itself also remembers a folder the player picked when none of
//! these worked (`Source.remembered`, src/main.zig).
//!
//! A directory only counts as an install if it contains `odf` and `SOD`
//! folders; that catches pointing at the parent folder, and leftovers of
//! an uninstalled copy (which can keep `odf` but not the models).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const env_var = "OPENSA2_DATA";

/// Places a retail or GOG install usually ends up. Tried in order.
pub const default_locations: []const []const u8 = switch (builtin.os.tag) {
    .windows => &.{
        "C:\\Program Files (x86)\\Activision\\Star Trek Armada II",
        "C:\\Program Files\\Activision\\Star Trek Armada II",
        "C:\\GOG Games\\Star Trek Armada II",
        "C:\\Program Files (x86)\\GOG Galaxy\\Games\\Star Trek Armada II",
    },
    else => &.{},
};

pub const Source = enum {
    flag,
    env,
    exe_dir,
    default_location,
    remembered,

    pub fn describe(source: Source) []const u8 {
        return switch (source) {
            .flag => "--data flag",
            .env => env_var ++ " environment variable",
            .exe_dir => "the executable's folder",
            .default_location => "default install location",
            .remembered => "the folder chosen before",
        };
    }
};

pub const Install = struct {
    path: []const u8,
    /// Opened with iteration enabled.
    dir: Io.Dir,
    source: Source,

    pub fn close(self: *Install, io: Io) void {
        self.dir.close(io);
        self.* = undefined;
    }
};

pub const OpenError = error{
    /// No path was given and none of the defaults exist.
    InstallNotFound,
    /// The directory exists but does not look like Armada II.
    NotAnArmada2Install,
} || Io.Dir.OpenError;

/// Holds the executable's folder when that is the install (`Install.path`
/// points into it).
var exe_dir_buf: [4096]u8 = undefined;

pub fn open(io: Io, explicit_path: ?[]const u8, environ: *const std.process.Environ.Map) OpenError!Install {
    if (explicit_path) |path| return openAt(io, path, .flag);
    if (environ.get(env_var)) |path| {
        if (path.len != 0) return openAt(io, path, .env);
    }
    // A copy dropped into the game's folder finds it there, ahead of any
    // other install.
    if (std.process.executableDirPath(io, &exe_dir_buf)) |n| {
        if (openAt(io, exe_dir_buf[0..n], .exe_dir)) |found| return found else |_| {}
    } else |_| {}
    for (default_locations) |path| {
        if (openAt(io, path, .default_location)) |found| return found else |_| {}
    }
    return error.InstallNotFound;
}

pub fn openAt(io: Io, path: []const u8, source: Source) OpenError!Install {
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    errdefer dir.close(io);
    if (!looksLikeInstall(io, dir)) return error.NotAnArmada2Install;
    return .{ .path = path, .dir = dir, .source = source };
}

fn looksLikeInstall(io: Io, dir: Io.Dir) bool {
    // Both the unit definitions and the models: an uninstalled copy can
    // leave its odf folder behind (and saves) without the rest, and must
    // not win over a real install further down the list.
    return hasDir(io, dir, &.{ "odf", "ODF" }) and hasDir(io, dir, &.{ "SOD", "sod", "Sod" });
}

/// Whether `dir` has a subfolder by one of `names` (installs differ in
/// case; case-sensitive file systems see the copy's exact names).
fn hasDir(io: Io, dir: Io.Dir, names: []const []const u8) bool {
    for (names) |name| {
        var sub = dir.openDir(io, name, .{}) catch continue;
        sub.close(io);
        return true;
    }
    return false;
}

/// Human-readable explanation for `open` failures, for tool error output.
pub fn explain(err: OpenError) []const u8 {
    return switch (err) {
        error.InstallNotFound => "no Armada II install found; put opensa2 in the game's folder, pass --data <path> or set " ++ env_var,
        error.NotAnArmada2Install => "that folder has no 'odf' and 'SOD' subfolders, so it is not an Armada II install",
        error.FileNotFound => "that folder does not exist",
        error.NotDir => "that path is not a folder",
        error.AccessDenied, error.PermissionDenied => "permission denied opening that folder",
        else => "could not open that folder",
    };
}
