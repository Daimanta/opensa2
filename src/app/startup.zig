//! Starting opensa2: finding the player's Armada II install (or asking
//! for it), reading the maps, settings folder and campaign progress, then
//! running the window (app.zig). Startup failures end here (`fail`).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sokol = @import("sokol");
const sapp = sokol.app;
const armada = @import("armada");
const build_options = @import("build_options");
const render = @import("render");
const play = @import("play");
const app = @import("app.zig");
const events = @import("events.zig");
const state = &@import("state.zig").state;
const onInit = app.onInit;
const onFrame = app.onFrame;
const onCleanup = app.onCleanup;
const onEvent = events.onEvent;

pub fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("opensa2: " ++ fmt ++ "\n", args);
    // Started from Explorer the console may be gone at once: a message box
    // too.
    var buf: [2048]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch fmt;
    _ = armada.dialog.message(std.heap.page_allocator, text, .failure, false);
    std.process.exit(1);
}

/// The file in our own folder holding the install folder the player
/// picked.
pub const remembered_install = "install.txt";

/// The player's Armada II install: as install.open finds it, else the
/// folder picked before, else (Windows) one the player picks now, which
/// is remembered. OpenSA2 needs the player's own copy of the game: it
/// reads the game's files from there and ships none of them.
pub fn findInstall(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, data_path: ?[]const u8, environ: *const std.process.Environ.Map) armada.install.Install {
    const first_err = if (armada.install.open(io, data_path, environ)) |found| return found else |err| err;
    // A path the player gave (--data, OPENSA2_DATA) is what they want.
    const given = data_path orelse environ.get(armada.install.env_var);
    if (given) |path| if (path.len > 0)
        fail("Star Trek Armada II was not found at {s}: {s}.", .{ path, armada.install.explain(first_err) });

    var user = armada.userdata.UserData.open(io, arena, environ);
    defer user.close(io);
    if (user.read(io, arena, remembered_install, 4096)) |bytes| {
        const path = std.mem.trim(u8, bytes, " \t\r\n");
        if (path.len > 0) if (armada.install.openAt(io, path, .remembered)) |found| return found else |_| {};
    }

    const intro =
        \\OpenSA2 needs your own installed copy of Star Trek Armada II: it reads the game's files from there and comes with none of them.
        \\
        \\No install was found in OpenSA2's own folder or in the usual places. Choose the folder Armada II is installed in (the one holding Armada2.exe).
        \\
        \\You can also put OpenSA2 in the game's folder, start it with --data <folder>, or set OPENSA2_DATA.
    ++ (if (@import("builtin").os.tag == .windows) "" else
        \\
        \\
        \\On Linux and macOS the game is usually installed with Wine: look in the Wine prefix's drive_c folder.
    );
    if (!armada.dialog.message(gpa, intro, .info, true))
        fail("{s}", .{armada.install.explain(first_err)});
    while (true) {
        const picked = armada.dialog.pickFolder(gpa, "Choose your Star Trek Armada II folder") orelse
            fail("{s}", .{armada.install.explain(first_err)});
        const path = arena.dupe(u8, picked) catch fail("out of memory", .{});
        gpa.free(picked);
        if (armada.install.openAt(io, path, .remembered)) |found| {
            user.write(io, remembered_install, path) catch |err|
                std.debug.print("opensa2: cannot remember the install folder ({t})\n", .{err});
            return found;
        } else |err| {
            var buf: [1024]u8 = undefined;
            const why = std.fmt.bufPrint(&buf, "{s}\n\n{s}\n\nChoose another folder?", .{ path, armada.install.explain(err) }) catch "Choose another folder?";
            if (!armada.dialog.message(gpa, why, .failure, true))
                fail("{s}", .{armada.install.explain(err)});
        }
    }
}

/// Finds the install, reads what the shell needs from it and the player's
/// own folder, and runs the window until it closes.
pub fn start(init: std.process.Init, data_path: ?[]const u8, no_intro: bool) !void {
    const io = init.io;
    // The dialogs run zenity, kdialog or osascript outside Windows.
    armada.dialog.io = io;
    var install = findInstall(io, init.gpa, init.arena.allocator(), data_path, init.environ_map);
    defer install.close(io);
    var bitmaps = armada.files.openDir(io, install.dir, "bitmaps") catch
        fail("no bitmaps folder in {s}", .{install.path});
    defer bitmaps.close(io);
    const main_dir = armada.files.openDir(io, bitmaps, "main") catch
        fail("no bitmaps/main folder in {s}", .{install.path});

    var maps: std.ArrayList([]const u8) = .empty;
    if (armada.files.openDir(io, install.dir, "bzn")) |bzn_const| {
        var bzn = bzn_const;
        defer bzn.close(io);
        var it = bzn.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind == .file and std.ascii.startsWithIgnoreCase(entry.name, "mp") and std.ascii.endsWithIgnoreCase(entry.name, ".bzn"))
                try maps.append(init.arena.allocator(), try init.arena.allocator().dupe(u8, entry.name[0 .. entry.name.len - 4]));
        }
    } else |_| {}
    std.mem.sort([]const u8, maps.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.lessThan);
    state.* = .{ .io = io, .gpa = init.gpa, .main_dir = main_dir, .install_path = install.path, .maps = maps.items, .install_dir = install.dir, .no_intro = no_intro, .environ_map = init.environ_map };
    const arena = init.arena.allocator();
    state.user = armada.userdata.UserData.open(io, arena, init.environ_map);
    defer state.user.close(io);
    std.debug.print("opensa2 {s} ({s})\n", .{ build_options.version, build_options.git_hash });
    if (state.user.dir != null) std.debug.print("opensa2: settings and progress in {s}\n", .{state.user.path});
    state.progress_file = state.user.progress(io, arena, init.environ_map, install.dir, install.path);
    state.progress = armada.campaign.Progress.parse(state.progress_file);
    if (install.dir.readFileAlloc(io, "mshell.set", arena, .limited(64 * 1024))) |src| {
        state.missions = try armada.campaign.parseMissions(arena, src);
    } else |err| std.debug.print("opensa2: no mshell.set ({t})\n", .{err});
    sapp.run(.{
        .init_cb = onInit,
        .frame_cb = onFrame,
        .event_cb = onEvent,
        .cleanup_cb = onCleanup,
        .width = 1024,
        .height = 768,
        // As the play module wants it: missions run in this window.
        .sample_count = 4,
        .high_dpi = true,
        .window_title = "OpenSA2",
        // Full screen as the game starts, except in developer builds.
        .fullscreen = !build_options.debug,
        .logger = .{ .func = render.log.func },
    });
    state.main_dir.close(io);
}
