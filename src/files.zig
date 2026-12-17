//! Reading the install's files whatever the case of their names: the
//! install mixes cases ("Bitmaps", "SOD", "a2_fed01S.dsl"), and Linux and
//! macOS file systems match names exactly. The exact name is tried first,
//! then the folder is searched for one that differs only in case.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// The file `name` in `dir`, at most `limit` bytes, allocated with `gpa`;
/// error.FileNotFound when there is none by that name in any case.
pub fn read(io: Io, dir: Io.Dir, gpa: Allocator, name: []const u8, limit: Io.Limit) ![]u8 {
    if (dir.readFileAlloc(io, name, gpa, limit)) |bytes| return bytes else |_| {}
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .file and std.ascii.eqlIgnoreCase(entry.name, name))
            return dir.readFileAlloc(io, entry.name, gpa, limit);
    }
    return error.FileNotFound;
}

/// The subfolder `name` of `dir`, opened for iteration.
pub fn openDir(io: Io, dir: Io.Dir, name: []const u8) !Io.Dir {
    if (dir.openDir(io, name, .{ .iterate = true })) |d| return d else |_| {}
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory and std.ascii.eqlIgnoreCase(entry.name, name))
            return dir.openDir(io, entry.name, .{ .iterate = true });
    }
    return error.FileNotFound;
}

test "names match whatever their case" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "Bitmaps");
    try tmp.dir.writeFile(io, .{ .sub_path = "Bitmaps/MainBkgr.BMP", .data = "x" });
    var d = try openDir(io, tmp.dir, "bitmaps");
    defer d.close(io);
    const bytes = try read(io, d, std.testing.allocator, "mainbkgr.bmp", .limited(16));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("x", bytes);
    try std.testing.expectError(error.FileNotFound, read(io, d, std.testing.allocator, "none.bmp", .limited(16)));
}
