//! The Load Game and Save Game screens, and writing and reading saved
//! games (armada.savefile) in the player's save folder.

const std = @import("std");
const Io = std.Io;
const armada = @import("armada");
const play = @import("play");
const saveload_mod = @import("../frontend/saveload.zig");
const setup_mod = @import("../frontend/setup.zig");
const SaveLoad = saveload_mod.SaveLoad;
const mission = @import("mission.zig");
const screens = @import("screens.zig");
const stack = @import("stack.zig");
const state = &@import("state.zig").state;
const openGameSetup = screens.openGameSetup;
const startMission = mission.startMission;
const startSkirmish = mission.startSkirmish;

/// The Load Game or Save Game screen, over the screen it was opened from
/// (single player menu, in-game menu, instant action setup).
pub fn openSaveLoad(mode: saveload_mod.Mode) void {
    const sl = state.gpa.create(SaveLoad) catch return;
    const name = if (std.ascii.endsWithIgnoreCase(state.mission_name, ".bzn")) state.mission_name[0 .. state.mission_name.len - 4] else state.mission_name;
    sl.init(state.gpa, state.io, state.install_dir, state.user.dir, mode, name) catch |err| {
        state.gpa.destroy(sl);
        std.debug.print("opensa2: cannot open the {t} screen ({t})\n", .{ mode, err });
        return;
    };
    sl.audio = if (state.mission_arena != null) play.audio() else if (state.audio) |*a| a else null;
    sl.button_gain = armada.settings.Settings.gain(state.settings.button_volume);
    sl.in_game = state.mission_arena != null;
    stack.push(.{ .saveload = sl });
}

pub fn closeSaveLoad() void {
    stack.close(.saveload);
}

/// The file the `-Ddebug` quicksave keys use.
pub const quicksave_file = "quick.sav";

pub fn saveLoadResult(r: saveload_mod.Result) void {
    switch (r) {
        .none => {},
        .close => closeSaveLoad(),
        .save => |s| stack.get(.saveload).?.saved(saveGame(s.file, s.description)),
        .load => |file| loadGame(file),
    }
}

/// Writes the running mission to `file` in the save folder.
pub fn saveGame(file: []const u8, description: []const u8) bool {
    const user = state.user.dir orelse return false;
    var dir = user.createDirPathOpen(state.io, armada.savefile.folder, .{}) catch return false;
    defer dir.close(state.io);
    var out: std.Io.Writer.Allocating = .init(state.gpa);
    defer out.deinit();
    const now = std.Io.Clock.real.now(state.io);
    var players_buf: [8]armada.savefile.Player = undefined;
    const header: armada.savefile.Header = .{
        .time = @intCast(@divFloor(now.nanoseconds, std.time.ns_per_s)),
        .description = description,
        .kind = if (state.skirmish) .instant_action else .single,
        .mission = state.mission_name,
        .players = if (state.skirmish) players: {
            const sk = play.skirmishPlayers();
            const n = @min(sk.len, players_buf.len);
            for (players_buf[0..n], sk[0..n]) |*p, q| p.* = .{ .race = q.race, .side = q.side, .colour = q.colour };
            break :players players_buf[0..n];
        } else &.{},
        .campaign = if (state.campaign_mission) |c| @intCast(@backingInt(c.campaign)) else -1,
        .index = if (state.campaign_mission) |c| @intCast(c.index) else -1,
    };
    armada.savefile.writeHeader(&out.writer, header) catch return false;
    play.saveState(&out.writer) catch |err| {
        std.debug.print("opensa2: cannot save the game ({t})\n", .{err});
        return false;
    };
    dir.writeFile(state.io, .{ .sub_path = file, .data = out.written() }) catch |err| {
        std.debug.print("opensa2: cannot write {s} ({t})\n", .{ file, err });
        return false;
    };
    std.debug.print("opensa2: saved {s}/{s}/{s}\n", .{ state.user.path, armada.savefile.folder, file });
    return true;
}

/// Starts the saved mission in `file` (in the save folder), leaving any
/// mission running (no log, no progress).
pub fn loadGame(file: []const u8) void {
    const user = state.user.dir orelse return;
    var arena_state = std.heap.ArenaAllocator.init(state.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bytes = blk: {
        var dir = user.openDir(state.io, armada.savefile.folder, .{}) catch return;
        defer dir.close(state.io);
        break :blk dir.readFileAlloc(state.io, file, state.gpa, .limited(512 * 1024 * 1024)) catch |err| {
            std.debug.print("opensa2: cannot read {s} ({t})\n", .{ file, err });
            return;
        };
    };
    var r: std.Io.Reader = .fixed(bytes);
    const loaded = armada.savefile.readHeader(&r, a) catch |err| {
        state.gpa.free(bytes);
        state.message = switch (err) {
            error.OldSave => "That saved game is from an older development build of OpenSA2 and cannot be loaded",
            error.NewerSave => "That saved game is from a newer version of OpenSA2",
            else => "That saved game cannot be loaded",
        };
        closeSaveLoad();
        return;
    };
    const header = loaded.header;
    var name_buf: [64]u8 = undefined;
    const n = @min(header.mission.len, name_buf.len);
    @memcpy(name_buf[0..n], header.mission[0..n]);
    const name = name_buf[0..n];
    // The screens close; the game they lead to replaces them.
    stack.clear();
    if (state.mission_arena != null) {
        play.onCleanup();
        if (state.mission_arena) |*ma| ma.deinit();
        state.mission_arena = null;
    }
    if (state.load_bytes) |old| state.gpa.free(old);
    state.load_bytes = bytes;
    state.pending_load = bytes[r.seek..];
    state.pending_version = loaded.version;
    if (header.kind == .instant_action) {
        // The setup as saved: its map and players.
        const map = for (state.maps, 0..) |m, i| {
            if (std.ascii.eqlIgnoreCase(m, name)) break i;
        } else null;
        if (map == null or header.players.len < 2 or header.players.len > setup_mod.slots or !openGameSetup()) {
            state.pending_load = null;
            state.message = "That saved game cannot be loaded";
            return;
        }
        // The setup as saved: its map and players (race chosen, side as
        // a team).
        const gs = state.game_setup.?;
        gs.chooseMap(map.?);
        for (&gs.config.slots, 0..) |*sl, i| {
            if (i >= header.players.len) {
                sl.* = .{};
                continue;
            }
            const p = header.players[i];
            sl.kind = if (i == 0) .player else if (sl.kind == .empty or sl.kind == .player) .medium else sl.kind;
            sl.race = for (setup_mod.races, 0..) |rc, k| {
                if (std.ascii.eqlIgnoreCase(rc, p.race)) break @intCast(k);
            } else setup_mod.random_race;
            sl.team = if (p.side >= 1 and p.side <= 8) p.side - 1 else setup_mod.observer;
            sl.colour = p.colour;
        }
        startSkirmish();
        return;
    }
    state.campaign_mission = if (header.campaign >= 0 and header.campaign < 4)
        .{ .campaign = @fromBackingInt(@intCast(header.campaign)), .index = @intCast(@max(header.index, 0)) }
    else
        null;
    startMission(name);
}
