//! Native message boxes and the folder picker for finding the player's
//! Armada II install (Windows only; elsewhere they do nothing and the
//! console message is all there is).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const windows = builtin.os.tag == .windows;

const W = struct {
    const MB_OK: u32 = 0x0;
    const MB_OKCANCEL: u32 = 0x1;
    const MB_ICONERROR: u32 = 0x10;
    const MB_ICONINFORMATION: u32 = 0x40;
    const IDOK: c_int = 1;
    const BIF_RETURNONLYFSDIRS: u32 = 0x1;
    const BIF_NEWDIALOGSTYLE: u32 = 0x40;

    const BrowseInfo = extern struct {
        owner: ?*anyopaque = null,
        root: ?*anyopaque = null,
        display_name: ?[*]u16 = null,
        title: ?[*:0]const u16 = null,
        flags: u32 = 0,
        callback: ?*anyopaque = null,
        param: isize = 0,
        image: c_int = 0,
    };

    extern "user32" fn MessageBoxW(owner: ?*anyopaque, text: [*:0]const u16, caption: [*:0]const u16, kind: u32) callconv(.winapi) c_int;
    extern "shell32" fn SHBrowseForFolderW(info: *BrowseInfo) callconv(.winapi) ?*anyopaque;
    extern "shell32" fn SHGetPathFromIDListW(list: *anyopaque, path: [*]u16) callconv(.winapi) c_int;
    extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, mode: u32) callconv(.winapi) c_long;
    extern "ole32" fn CoTaskMemFree(p: ?*anyopaque) callconv(.winapi) void;
};

pub const caption = "OpenSA2";

pub const Kind = enum { info, failure };

/// Shows `text` with an OK button (and Cancel with `ask`); true for OK.
/// Without a native dialog: false when asking, true otherwise.
pub fn message(gpa: Allocator, text: []const u8, kind: Kind, ask: bool) bool {
    if (!windows) return !ask;
    const t = std.unicode.utf8ToUtf16LeAllocZ(gpa, text) catch return !ask;
    defer gpa.free(t);
    const icon = if (kind == .failure) W.MB_ICONERROR else W.MB_ICONINFORMATION;
    const buttons = if (ask) W.MB_OKCANCEL else W.MB_OK;
    return W.MessageBoxW(null, t, std.unicode.utf8ToUtf16LeStringLiteral(caption), icon | buttons) == W.IDOK;
}

/// Lets the player choose a folder: its path (UTF-8, in `gpa`), or null
/// when cancelled or without a native dialog.
pub fn pickFolder(gpa: Allocator, title: []const u8) ?[]u8 {
    if (!windows) return null;
    // The new-style dialog needs COM, apartment-threaded.
    _ = W.CoInitializeEx(null, 0x2);
    const t = std.unicode.utf8ToUtf16LeAllocZ(gpa, title) catch return null;
    defer gpa.free(t);
    var name: [260]u16 = undefined;
    var info: W.BrowseInfo = .{ .display_name = &name, .title = t, .flags = W.BIF_RETURNONLYFSDIRS | W.BIF_NEWDIALOGSTYLE };
    const list = W.SHBrowseForFolderW(&info) orelse return null;
    defer W.CoTaskMemFree(list);
    var path: [32768]u16 = undefined;
    if (W.SHGetPathFromIDListW(list, &path) == 0) return null;
    const n = std.mem.indexOfScalar(u16, &path, 0) orelse return null;
    return std.unicode.utf16LeToUtf8Alloc(gpa, path[0..n]) catch null;
}
