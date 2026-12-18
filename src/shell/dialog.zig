//! Message boxes and the folder picker for finding the player's Armada II
//! install. Windows: the system's own (MessageBoxW, SHBrowseForFolderW).
//! Linux: zenity, else kdialog. macOS: osascript. Without any of them the
//! console message is all there is. Elsewhere than Windows `io` must be
//! set first (startup does).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const windows = builtin.os.tag == .windows;
const macos = builtin.os.tag.isDarwin();

/// For running zenity, kdialog or osascript (not needed on Windows).
pub var io: ?std.Io = null;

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
    if (!windows) return toolMessage(gpa, text, kind, ask) orelse !ask;
    const t = std.unicode.utf8ToUtf16LeAllocZ(gpa, text) catch return !ask;
    defer gpa.free(t);
    const icon = if (kind == .failure) W.MB_ICONERROR else W.MB_ICONINFORMATION;
    const buttons = if (ask) W.MB_OKCANCEL else W.MB_OK;
    return W.MessageBoxW(null, t, std.unicode.utf8ToUtf16LeStringLiteral(caption), icon | buttons) == W.IDOK;
}

/// Lets the player choose a folder: its path (UTF-8, in `gpa`), or null
/// when cancelled or without a native dialog.
pub fn pickFolder(gpa: Allocator, title: []const u8) ?[]u8 {
    if (!windows) return toolPickFolder(gpa, title);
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

// ------------------------------------------------------------ Linux, macOS

/// Runs `argv`; its exit code (0: OK or chosen) and what it printed, or
/// null when it could not be run (not installed).
fn runTool(gpa: Allocator, argv: []const []const u8) ?struct { ok: bool, out: []u8 } {
    const i = io orelse return null;
    const r = std.process.run(gpa, i, .{ .argv = argv, .stdout_limit = .limited(64 * 1024), .stderr_limit = .limited(64 * 1024) }) catch return null;
    gpa.free(r.stderr);
    const ok = switch (r.term) {
        .exited => |c| c == 0,
        else => false,
    };
    // zenity and kdialog exit with 255 or so when there is no display.
    return .{ .ok = ok, .out = r.stdout };
}

/// The message with the desktop's tool; null without one.
fn toolMessage(gpa: Allocator, text: []const u8, kind: Kind, ask: bool) ?bool {
    if (macos) {
        // The text goes in as an argument, so nothing needs escaping.
        const script = if (ask)
            \\on run argv
            \\  display dialog (item 1 of argv) with title "OpenSA2" buttons {"Cancel", "OK"} default button "OK"
            \\end run
        else
            \\on run argv
            \\  display dialog (item 1 of argv) with title "OpenSA2" buttons {"OK"} default button "OK"
            \\end run
        ;
        const r = runTool(gpa, &.{ "osascript", "-e", script, text }) orelse return null;
        gpa.free(r.out);
        return r.ok;
    }
    const zenity_kind = if (ask) "--question" else if (kind == .failure) "--error" else "--info";
    if (runTool(gpa, &.{ "zenity", zenity_kind, "--title=OpenSA2", "--width=500", "--text", text })) |r| {
        gpa.free(r.out);
        return r.ok;
    }
    const kdialog_kind = if (ask) "--yesno" else if (kind == .failure) "--error" else "--msgbox";
    if (runTool(gpa, &.{ "kdialog", "--title", "OpenSA2", kdialog_kind, text })) |r| {
        gpa.free(r.out);
        return r.ok;
    }
    return null;
}

/// A folder chosen with the desktop's tool (its path in `gpa`), or null.
fn toolPickFolder(gpa: Allocator, title: []const u8) ?[]u8 {
    const r = if (macos)
        runTool(gpa, &.{ "osascript", "-e", "on run argv\nreturn POSIX path of (choose folder with prompt (item 1 of argv))\nend run", title })
    else
        runTool(gpa, &.{ "zenity", "--file-selection", "--directory", "--title", title }) orelse
            runTool(gpa, &.{ "kdialog", "--title", title, "--getexistingdirectory", "." });
    const got = r orelse return null;
    defer gpa.free(got.out);
    if (!got.ok) return null;
    var path = std.mem.trim(u8, got.out, " \t\r\n");
    // osascript ends a folder with "/".
    if (path.len > 1 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
    if (path.len == 0) return null;
    return gpa.dupe(u8, path) catch null;
}
