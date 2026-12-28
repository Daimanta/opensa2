//! The chat line and its messages, and the developer commands (`-Ddebug`).

const std = @import("std");
const Io = std.Io;
const sokol = @import("sokol");
const sapp = sokol.app;
const sdtx = sokol.debugtext;
const armada = @import("armada");
const sim = armada.sim;
const build_options = @import("build_options");
const state = &@import("state.zig").state;
const link = &@import("link.zig").link;
const ChatLine = @import("state.zig").ChatLine;
const ChatText = @import("state.zig").ChatText;
const groundPoint = @import("input.zig").groundPoint;
const toRender = @import("frame.zig").toRender;
const syncSpawned = @import("models.zig").syncSpawned;
const textAt = @import("hud.zig").textAt;

/// ChatDisplay::Add (0x51d260): a line that stays SCROLL_INTERVAL (5 s);
/// at most 10, the oldest goes first.
pub fn chatAdd(text: []const u8, colour: [4]f32) void {
    if (state.chat_count == state.chat_lines.len) {
        std.mem.copyForwards(ChatText, state.chat_lines[0 .. state.chat_lines.len - 1], state.chat_lines[1..]);
        state.chat_count -= 1;
    }
    var line: ChatText = .{ .colour = colour, .until = @as(f64, state.time) + 5 };
    line.len = @min(text.len, line.buf.len);
    @memcpy(line.buf[0..line.len], text[0..line.len]);
    state.chat_lines[state.chat_count] = line;
    state.chat_count += 1;
}

/// ChatDisplay::Render (0x51d3c0): the lines from (10, 150) of the
/// screen, DEFAULT_CHAT_TEXT_HEIGHT (15) apart, each in its colour.
pub fn drawChatDisplay(w: f32, h: f32) void {
    while (state.chat_count > 0 and state.chat_lines[0].until <= @as(f64, state.time)) {
        std.mem.copyForwards(ChatText, state.chat_lines[0 .. state.chat_lines.len - 1], state.chat_lines[1..]);
        state.chat_count -= 1;
    }
    if (state.chat_count == 0) return;
    const hd = if (state.hud) |*x| x else return;
    const u = &state.hud_ui;
    u.begin(w, h);
    const sx = hd.screen[0] / 1024.0;
    const sy = hd.screen[1] / 768.0;
    for (state.chat_lines[0..state.chat_count], 0..) |*l, i| {
        const y = (150 + @as(f32, @floatFromInt(i)) * 15) * sy;
        const text = l.buf[0..l.len];
        hd.text(u, 15 * sy, 10 * sx + 1, y + 1, .{ 0, 0, 0, 1 }, text);
        hd.text(u, 15 * sy, 10 * sx, y, l.colour, text);
    }
}

/// Keys while the chat box is open: typing, Backspace, Enter sends,
/// Escape closes. True when the event was used.
pub fn chatEvent(e: *const sapp.Event) bool {
    const line = &state.chat.?;
    switch (e.type) {
        .CHAR => {
            const c = e.char_code;
            if (c >= 32 and c < 127 and line.len < line.buf.len) {
                line.buf[line.len] = @intCast(c);
                line.len += 1;
            }
            return true;
        },
        .KEY_DOWN => {
            switch (e.key_code) {
                .BACKSPACE => line.len -|= 1,
                .ESCAPE => state.chat = null,
                .ENTER, .KP_ENTER => {
                    var text: [64]u8 = undefined;
                    const n = line.len;
                    @memcpy(text[0..n], line.buf[0..n]);
                    state.chat = null;
                    if (build_options.debug and n > 0 and text[0] == '/') {
                        devCommand(text[1..n]);
                    } else if (!cheatCode(text[0..n])) std.debug.print("chat: {s}\n", .{text[0..n]});
                },
                else => {},
            }
            return true;
        },
        .KEY_UP => return true,
        else => return false,
    }
}

/// A note on screen for a few seconds (`-Ddebug` builds: the shell's
/// quicksave keys).
pub fn devMessage(text: []const u8) void {
    devNote("{s}", .{text});
}

/// /perf: once a second, frames per second, the worst frame, sokol's
/// (smoothed) frame time, and the simulation steps' average and worst.
pub fn perfFrame() void {
    const now = std.Io.Clock.awake.now(state.io).nanoseconds;
    if (state.perf_last_frame == 0) {
        state.perf_last_frame = now;
        state.perf_window_start = now;
        return;
    }
    const frame = now - state.perf_last_frame;
    state.perf_last_frame = now;
    state.perf_frames += 1;
    state.perf_frame_worst = @max(state.perf_frame_worst, frame);
    const window = now - state.perf_window_start;
    if (window < std.time.ns_per_s) return;
    const fps = @as(f64, @floatFromInt(state.perf_frames)) * std.time.ns_per_s / @as(f64, @floatFromInt(window));
    const avg_step: f64 = if (state.perf_steps > 0) @as(f64, @floatFromInt(state.perf_step_total)) / @as(f64, @floatFromInt(state.perf_steps)) / 1e6 else 0;
    devNote("{d:.0} fps, worst frame {d:.1} ms, sokol dt {d:.1} ms, {d} steps avg {d:.2} ms worst {d:.1} ms", .{
        fps,                         @as(f64, @floatFromInt(state.perf_frame_worst)) / 1e6,
        sapp.frameDuration() * 1000, state.perf_steps,
        avg_step,                    @as(f64, @floatFromInt(state.perf_step_worst)) / 1e6,
    });
    state.perf_window_start = now;
    state.perf_frames = 0;
    state.perf_frame_worst = 0;
    state.perf_steps = 0;
    state.perf_step_total = 0;
    state.perf_step_worst = 0;
}

/// Shows the answer to a developer command for a few seconds.
pub fn devNote(comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(&state.dev_note, fmt, args) catch state.dev_note[0..0];
    state.dev_note_len = s.len;
    state.dev_note_time = 5;
    std.debug.print("dev: {s}\n", .{s});
}

/// Developer chat commands of `-Ddebug` builds (typed after a '/'), for
/// testing by hand. None is in the original.
pub fn devCommand(line: []const u8) void {
    const m = &(state.map orelse return);
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    const cmd = it.next() orelse return;
    const Flag = struct { name: []const u8, field: []const u8 };
    const flags = [_]Flag{
        .{ .name = "peace", .field = "peace" },   .{ .name = "god", .field = "god" },
        .{ .name = "fast", .field = "fast" },     .{ .name = "techall", .field = "tech_all" },
        .{ .name = "reveal", .field = "reveal" },
    };
    inline for (flags) |f| if (std.ascii.eqlIgnoreCase(cmd, f.name)) {
        @field(state.dev, f.field) = !@field(state.dev, f.field);
        devNote("{s} {s}", .{ f.name, if (@field(state.dev, f.field)) "on" else "off" });
        return;
    };
    if (std.ascii.eqlIgnoreCase(cmd, "perf")) {
        state.perf = !state.perf;
        state.perf_last_frame = 0;
        devNote("perf {s}", .{if (state.perf) "on" else "off"});
        return;
    }
    if (std.ascii.eqlIgnoreCase(cmd, "res")) {
        const r = &m.world.teams[1];
        inline for (.{ "dilithium", "metal", "latinum", "biomatter", "crew", "officers" }) |k| {
            @field(r, k) = @max(@field(r, k), 10000);
        }
        devNote("resources topped up", .{});
    } else if (std.ascii.eqlIgnoreCase(cmd, "spawn")) {
        const name = it.next() orelse return devNote("usage: /spawn <odf> [team]", .{});
        const team = std.fmt.parseInt(i32, it.next() orelse "2", 10) catch 2;
        const t = state.types.get(name) catch return devNote("out of memory", .{});
        if (t.missing) return devNote("no such object: {s}", .{name});
        const at = groundPoint(0) orelse return devNote("point at the map", .{});
        _ = m.world.spawn(sim.makeEntity(t, team, toRender(at), 0, "dev")) catch return;
        syncSpawned(m);
        devNote("spawned {s} for team {d}", .{ name, team });
    } else if (std.ascii.eqlIgnoreCase(cmd, "colonize") or std.ascii.eqlIgnoreCase(cmd, "colonise")) {
        var n: usize = 0;
        for (m.selection.items) |sel| {
            const e = &m.world.entities.items[m.placed.items[sel].entity];
            const t = e.object_type orelse continue;
            if (t.kind != .planet or !t.colonizable) continue;
            e.colonized_by = 1;
            // A colony without crew is lost at once.
            e.crew = @max(e.crew, 200);
            e.population = @max(e.population, m.world.pop_levels[1], 1);
            n += 1;
        }
        devNote("{d} planet(s) colonised for team 1", .{n});
    } else if (std.ascii.eqlIgnoreCase(cmd, "hurt")) {
        const pct = std.fmt.parseFloat(f32, it.next() orelse "50") catch 50;
        for (m.selection.items) |sel| {
            const e = &m.world.entities.items[m.placed.items[sel].entity];
            const t = e.object_type orelse continue;
            e.shields = 0;
            e.health = @max(e.health - t.max_health * pct / 100, 1);
        }
        devNote("selection hurt by {d:.0}% (shields down)", .{pct});
    } else {
        devNote("commands: peace god fast techall reveal res spawn <odf> [team] colonize hurt [pct]", .{});
    }
}

/// The game's chat cheat codes (CheatCodes::Compare 0x518f50, exact
/// lower-case text): kobayashimaru wins the mission at once,
/// kobayashimaru_lost loses it (AiMission::DoEndOfMission), and
/// showmethemoney gives the player 2000 dilithium.
pub fn cheatCode(text: []const u8) bool {
    const m = &(state.map orelse return false);
    if (std.mem.eql(u8, text, "kobayashimaru") or std.mem.eql(u8, text, "kobayashimaru_lost")) {
        // Ends a mission's script; a skirmish has none yet.
        const run = state.mission orelse return false;
        run.game.outcome = .{ .success = text.len == "kobayashimaru".len, .at = 0, .text = "" };
        run.outcome_tick = null;
        return true;
    }
    if (std.mem.eql(u8, text, "showmethemoney")) {
        m.world.teams[1].dilithium += 2000;
        return true;
    }
    return false;
}

/// The chat line as TextInput_Update (0x65f150) draws it: the prompt and
/// what is typed in the default font, at the region's corner (10, 400 of
/// the screen, In_Game_Chat_Setup_Chat), in the player's minimap colour
/// (Team+0x14) over a black shadow.
pub fn drawChatLine(line: *const ChatLine, w: f32, h: f32) void {
    var buf: [160]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{s}: {s}", .{ link.player_name, line.buf[0..line.len] }) catch return;
    const c = if (state.map) |*m| m.player_map_rgb else [3]f32{ 0, 1, 0 };
    if (state.hud) |*hd| {
        const u = &state.hud_ui;
        u.begin(w, h);
        // The region is in screen pixels; at the usual 1024x768 its corner
        // sits just below the middle on the left.
        const x = hd.screen[0] * 10.0 / 1024.0;
        const y = hd.screen[1] * 400.0 / 768.0;
        const size: f32 = 20;
        hd.text(u, size, x + 2, y + 2, .{ 0, 0, 0, 1 }, text);
        hd.text(u, size, x, y, .{ c[0], c[1], c[2], 1 }, text);
    } else {
        sdtx.color3f(c[0], c[1], c[2]);
        textAt(10, h * 400.0 / 768.0);
        sdtx.print("{s}", .{text});
    }
}
