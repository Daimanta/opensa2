//! The objectives and communications panels.

const std = @import("std");
const Allocator = std.mem.Allocator;
const armada = @import("armada");
const render = @import("render");
const sim = armada.sim;
const state = &@import("state.zig").state;
const HudButton = @import("state.zig").HudButton;
const MapState = @import("state.zig").MapState;
const addButton = @import("hud.zig").addButton;
const announce = @import("sound.zig").announce;
const buttonTint = @import("tooltips.zig").buttonTint;
const chatAdd = @import("chat.zig").chatAdd;
const drawTooltip = @import("tooltips.zig").drawTooltip;
const hoverTime = @import("tooltips.zig").hoverTime;
const offset = @import("hud.zig").offset;
const spriteKey = @import("hud.zig").spriteKey;
const tooltipDelay = @import("tooltips.zig").tooltipDelay;
const uiString = @import("tooltips.zig").uiString;
const wrapText = @import("tooltips.zig").wrapText;

/// The mission's objectives: the first objectives/<map>_*.txt (read from
/// the install at run time).
pub fn loadObjectives(arena: Allocator, map_stem: []const u8) ![]const u8 {
    var dir = try armada.files.openDir(state.io, state.install.dir, "objectives");
    defer dir.close(state.io);
    var best: ?[]const u8 = null;
    var it = dir.iterate();
    while (try it.next(state.io)) |entry| {
        if (entry.name.len <= map_stem.len or !std.ascii.startsWithIgnoreCase(entry.name, map_stem) or entry.name[map_stem.len] != '_') continue;
        if (best == null or std.ascii.lessThanIgnoreCase(entry.name, best.?)) best = try arena.dupe(u8, entry.name);
    }
    const name = best orelse return "";
    return dir.readFileAlloc(state.io, name, arena, .limited(64 * 1024));
}

/// The objectives window (objectivesPanelArea, frame
/// objectivesBackgroundPanel): the mission's title, the briefing summary,
/// the objectives with their done boxes, the hint, and the OK button. The
/// text file holds the title on its first line, then the summary, the
/// objectives ("*" lines), then the hint.
/// The objectives box is open when a mission starts: g_objectivesDisplay
/// is created shown (DisplayInterface's hidden flag +0x16 starts false)
/// and nothing hides it, but a cineractive covers the game's displays.
/// So it shows once the opening cutscene ends or is skipped, or at once
/// if the mission has none. Opening it this way does not pause the game
/// (g_gameProcessObjectivesPause is only set by the toggle keys and the
/// button). Waits for the script's first tick, which starts the cutscene.
pub fn openStartObjectives(run: anytype, cineractive: bool) void {
    if (run.start_objectives_done or cineractive) return;
    const m = &(state.map orelse return);
    if (m.world.tick == 0) return;
    run.start_objectives_done = true;
    if (m.objectives.len > 0) state.show_objectives = true;
}

pub fn drawObjectives(m: *const MapState, w: f32, h: f32) void {
    _ = w;
    _ = h;
    const hd = if (state.hud) |*x| x else return;
    const u = &state.hud_ui;
    // A centred window over the whole screen: no corner-panel anchoring
    // (its corners reach into the minimap's and portrait's rectangles).
    const anchors_saved = u.anchor_count;
    u.anchor_count = 0;
    defer u.anchor_count = anchors_saved;
    const panel = hd.rect("objectivesPanelArea") orelse return;
    hd.drawPanel(u, "objectivesPanelArea", "objectivesBackgroundPanel");
    {
        const p0 = u.toWindow(panel.x, panel.y);
        addButton(.{ .x = p0[0], .y = p0[1], .w = panel.w * u.scale, .h = panel.h * u.scale, .action = .panel });
    }
    const colour = struct {
        pub fn f(hdx: *const render.hud.Hud, key: []const u8, fallback: [3]f32) [4]f32 {
            const c = hdx.colour(key, fallback);
            return .{ c[0], c[1], c[2], 1 };
        }
    }.f;
    const title_c = colour(hd, "objectivesTitleColor", .{ 1, 1, 1 });
    const header_c = colour(hd, "objectivesSummaryColor", .{ 0.8, 1, 1 });
    const obj_header_c = colour(hd, "objectivesHeaderColor", .{ 0.8, 1, 1 });
    const text_c = colour(hd, "objectivesTextColor", .{ 1, 1, 1 });
    const done_mask: u32 = if (state.mission) |run| run.game.presentation.objectives_done else 0;

    // Split the text.
    var title: []const u8 = "";
    var summary: [8][]const u8 = undefined;
    var n_summary: usize = 0;
    var goals: [16][]const u8 = undefined;
    var n_goals: usize = 0;
    var hint: [8][]const u8 = undefined;
    var n_hint: usize = 0;
    var lines = std.mem.splitAny(u8, m.objectives, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0) continue;
        if (title.len == 0) {
            title = line;
        } else if (line[0] == '*') {
            if (n_goals < goals.len) {
                goals[n_goals] = std.mem.trimStart(u8, line[1..], " \t");
                n_goals += 1;
            }
        } else if (n_goals == 0) {
            if (n_summary < summary.len) {
                summary[n_summary] = line;
                n_summary += 1;
            }
        } else if (n_hint < hint.len) {
            hint[n_hint] = line;
            n_hint += 1;
        }
    }

    const body: f32 = 19;
    if (hd.rect("objectivesTitleArea")) |r| hd.textCentered(u, 24, offset(panel, r), title_c, if (title.len > 0) title else "-");
    if (hd.rect("objectivesSummaryHeaderArea")) |r| {
        const a = offset(panel, r);
        hd.text(u, 24, a.x, a.y, header_c, uiString("GUI_OD_BRIEFING_SUMMARY", "BRIEFING SUMMARY:"));
    }
    if (hd.rect("objectivesTextArea")) |r| {
        const a = offset(panel, r);
        var y = a.y;
        for (summary[0..n_summary]) |line| y = wrapText(hd, u, body, a.x, y, a.w - 60, text_c, line);
    }
    if (hd.rect("objectivesHeaderArea")) |r| {
        const a = offset(panel, r);
        hd.text(u, 24, a.x, a.y, obj_header_c, uiString("GUI_OD_OBJECTIVES", "OBJECTIVES:"));
        var y = a.y + r.h + 10;
        const box_w = hd.textWidth(body, "[ ] ");
        for (goals[0..n_goals], 0..) |g, i| {
            const done = i < 32 and done_mask & (@as(u32, 1) << @intCast(i)) != 0;
            hd.text(u, body, a.x, y, text_c, if (done) "[x]" else "[ ]");
            y = wrapText(hd, u, body, a.x + box_w, y, a.w - 60 - box_w, text_c, g) + 8;
        }
        y += body;
        for (hint[0..n_hint]) |line| y = wrapText(hd, u, body, a.x + box_w, y, a.w - 60 - box_w, text_c, line);
    }
    if (n_goals == 0 and title.len == 0) if (hd.rect("objectivesTextArea")) |r| {
        const a = offset(panel, r);
        hd.text(u, body, a.x, a.y, text_c, "No objectives for this map.");
    };
    // The OK button closes the window.
    if (hd.rect("objectivesOkayButtonArea")) |r| {
        const a = offset(panel, r);
        const p0 = u.toWindow(a.x, a.y);
        const button: HudButton = .{ .x = p0[0], .y = p0[1], .w = a.w * u.scale, .h = a.h * u.scale, .action = .objectives };
        const hot = button.contains(state.mouse[0], state.mouse[1]);
        _ = hd.drawSprite(u, spriteKey(hd, "objectivesOkayButtonImage", "obj_okay_button"), a, buttonTint(hot));
        hd.textCentered(u, 24, a, .{ 1, 1, 1, 1 }, uiString("GUI_POP_OBJ_BUTTON", "OK"));
        addButton(button);
        if (hoverTime(1, hot) >= tooltipDelay(hd)) drawTooltip(hd, u, &.{uiString("GUI_POP_OBJ_TOOLTIP", "Return to the game.")});
    }
}

/// What the comm panel's resource rows step through (TransferDetails,
/// CommDisplay's constructor 0x512130): the starting amount, the range
/// the up and down buttons keep it in, and their step. `name` makes the
/// layout keys (comm<Name>UpButtonArea ..).
pub const CommResource = struct { name: []const u8, default: i32, min: i32, max: i32, step: i32, to_key: []const u8, to_text: []const u8 };

pub const comm_resources = [_]CommResource{
    .{ .name = "Dilithium", .default = 1000, .min = 100, .max = 10000, .step = 100, .to_key = "GUI_POP_COMM_MSG_DLTH_TO", .to_text = "dilithium to" },
    .{ .name = "Metal", .default = 500, .min = 100, .max = 5000, .step = 100, .to_key = "GUI_POP_COMM_MSG_METAL_TO", .to_text = "metal to" },
    .{ .name = "Crew", .default = 100, .min = 10, .max = 1000, .step = 10, .to_key = "GUI_POP_COMM_MSG_CREW_TO", .to_text = "crew to" },
    .{ .name = "Latinum", .default = 100, .min = 10, .max = 1000, .step = 10, .to_key = "GUI_POP_COMM_MSG_LATINUM_TO", .to_text = "latinum to" },
    .{ .name = "Biomatter", .default = 1000, .min = 100, .max = 10000, .step = 100, .to_key = "GUI_POP_COMM_MSG_BIOMATTER_TO", .to_text = "biomatter to" },
};

pub const CommStep = struct { kind: sim.GiveKind, up: bool };

pub fn commPlayerName(t: i32, buf: []u8) []const u8 {
    if (state.skirmish) |sk| if (t >= 1 and t <= sk.players.len) {
        const p = sk.players[@intCast(t - 1)];
        if (p.name.len > 0) return p.name;
    };
    return std.fmt.bufPrint(buf, "Player {d}", .{t}) catch "";
}

/// GiveResourceCallback (0x515420): the amount set for `kind` to the
/// chosen player, announced in the chat (AnnounceResourceGiven 0x510e30:
/// GUI_POP_COMM_MSG_GAVE, the amount, "<resource> to", the name).
pub fn commGiveResource(m: *MapState, kind: sim.GiveKind) void {
    const amount: f32 = @floatFromInt(state.comm_amounts[@backingInt(kind)]);
    const given = m.world.giveResource(1, state.comm_team, kind, amount);
    if (given <= 0) return;
    // CommDisplay::AnnounceResourceGiven: the TransferResource's voice
    // (GetVO: DilithiumTransferred, MetalTransferred, ...).
    announce(switch (kind) {
        .dilithium => "DilithiumTransferred",
        .metal => "MetalTransferred",
        .crew => "CrewTransferred",
        .latinum => "LatinumTransferred",
        .biomatter => "BiomatterTransferred",
    }, 1, null, m.player_race);
    const r = comm_resources[@backingInt(kind)];
    var nb: [32]u8 = undefined;
    var buf: [160]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{s} {d:.0} {s} {s}{s}", .{
        uiString("GUI_POP_COMM_MSG_GAVE", "You gave"), given,                                uiString(r.to_key, r.to_text),
        commPlayerName(state.comm_team, &nb),          uiString("GUI_CP_SENTENCE_END", "."),
    }) catch return;
    chatAdd(line, .{ 1, 1, 1, 1 });
}

/// GiveUnitsCallback (0x515260): the selected crafts to the chosen
/// player (GUI_POP_COMM_MSG_UNITS and the name in the chat). The panel
/// stays open; the crafts given leave the selection.
pub fn commGiveUnits(m: *MapState) void {
    var ids: [256]u32 = undefined;
    var n: usize = 0;
    for (m.selection.items) |i| {
        if (n == ids.len) break;
        ids[n] = m.world.entities.items[m.placed.items[i].entity].id;
        n += 1;
    }
    if (m.world.giveUnits(1, state.comm_team, ids[0..n]) == 0) return;
    announce("UnitsTransferred", 1, null, m.player_race);
    var k: usize = 0;
    while (k < m.selection.items.len) {
        const e = &m.world.entities.items[m.placed.items[m.selection.items[k]].entity];
        if (e.team != 1) _ = m.selection.orderedRemove(k) else k += 1;
    }
    var nb: [32]u8 = undefined;
    var buf: [160]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{s} {s}{s}", .{ uiString("GUI_POP_COMM_MSG_UNITS", "You gave units to"), commPlayerName(state.comm_team, &nb), uiString("GUI_CP_SENTENCE_END", ".") }) catch return;
    chatAdd(line, .{ 1, 1, 1, 1 });
}

/// StandardButton's colorDisabled (button.odf), for buttons that cannot
/// be used.
pub fn disabledTint() [4]f32 {
    var c: [4]f32 = .{ 0.3, 0.3, 0.3, 1 };
    if (state.odfs.resolve(state.gpa, "button")) |obj_const| {
        var obj = obj_const;
        defer armada.odf.deinitObject(&obj, state.gpa);
        const toks = obj.getList("colorDisabled");
        if (toks.len >= 3) for (0..3) |k| {
            c[k] = armada.odf.parseFloat(toks[k].text) orelse c[k];
        };
    } else |_| {}
    return c;
}

/// One of the comm panel's buttons: `<base>Area` within `origin`, its
/// `<base>Image` sprite (and `<base>Text`, `<base>Tooltip` strings). A
/// disabled button is drawn dim and takes no click. `checked` draws the
/// toggle's `<base>Toggle` sprite over it.
pub fn commButton(hd: *render.hud.Hud, u: *const render.ui.Ui, origin: render.ui.Rect, base: []const u8, image: []const u8, action: @FieldType(HudButton, "action"), enabled: bool, checked: bool, hover_id: u32) void {
    var kb: [80]u8 = undefined;
    const r = hd.rect(std.fmt.bufPrint(&kb, "{s}Area", .{base}) catch return) orelse return;
    const a = offset(origin, r);
    const p0 = u.toWindow(a.x, a.y);
    const button: HudButton = .{ .x = p0[0], .y = p0[1], .w = a.w * u.scale, .h = a.h * u.scale, .action = if (enabled) action else .panel };
    const hot = button.contains(state.mouse[0], state.mouse[1]);
    const tint = if (enabled) buttonTint(hot) else disabledTint();
    _ = hd.drawSprite(u, spriteKey(hd, std.fmt.bufPrint(&kb, "{s}Image", .{base}) catch return, image), a, tint);
    if (checked) {
        var tb: [80]u8 = undefined;
        const toggle = spriteKey(hd, std.fmt.bufPrint(&tb, "{s}Toggle", .{base}) catch return, "comm_toggle_check");
        _ = hd.drawSprite(u, toggle, a, tint);
    }
    const text_key = spriteKey(hd, std.fmt.bufPrint(&kb, "{s}Text", .{base}) catch return, "");
    if (text_key.len > 0) hd.textCentered(u, 24, a, if (enabled) .{ 1, 1, 1, 1 } else .{ 0.6, 0.6, 0.6, 1 }, uiString(text_key, text_key));
    addButton(button);
    const tip_key = spriteKey(hd, std.fmt.bufPrint(&kb, "{s}Tooltip", .{base}) catch return, "");
    if (tip_key.len > 0 and hoverTime(hover_id, hot) >= tooltipDelay(hd)) drawTooltip(hd, u, &.{uiString(tip_key, tip_key)});
}

/// A comm panel label: `<base>TextLabel` at `<base>TextLabelArea`,
/// left-aligned and centred in height, in `<base>TextColor`.
pub fn commLabel(hd: *render.hud.Hud, u: *const render.ui.Ui, panel: render.ui.Rect, base: []const u8) void {
    var kb: [80]u8 = undefined;
    const r = hd.rect(std.fmt.bufPrint(&kb, "{s}TextLabelArea", .{base}) catch return) orelse return;
    const key = spriteKey(hd, std.fmt.bufPrint(&kb, "{s}TextLabel", .{base}) catch return, "");
    if (key.len == 0) return;
    const c = hd.colour(std.fmt.bufPrint(&kb, "{s}TextColor", .{base}) catch return, .{ 1, 1, 1 });
    const a = offset(panel, r);
    hd.text(u, 24, a.x, a.y + (a.h - 24) / 2, .{ c[0], c[1], c[2], 1 }, uiString(key, key));
}

/// The comm panel (CommDisplay, opened by the button panel's comm
/// button): a bar for each player in the game, the give section for the
/// chosen one, chat and the end-of-game options. Instant action is a
/// team game (GameSetup::getRelationshipType 1), so the bars show each
/// player's team where an alliance game has its stance buttons, and
/// allied victory is always on (its toggle is not there in instant
/// action). Chat needs a network game and is drawn disabled; so are the
/// bars' chat toggles for computer players (CommBar's constructor
/// 0x50ea40).
pub fn drawComm(m: *MapState, hd: *render.hud.Hud, u: *render.ui.Ui) void {
    const anchors_saved = u.anchor_count;
    u.anchor_count = 0;
    defer u.anchor_count = anchors_saved;
    const panel = hd.rect("commPanelArea") orelse return;
    hd.drawPanel(u, "commPanelArea", "commBackgroundPanel");
    {
        const p0 = u.toWindow(panel.x, panel.y);
        addButton(.{ .x = p0[0], .y = p0[1], .w = panel.w * u.scale, .h = panel.h * u.scale, .action = .panel });
    }
    const w = &m.world;
    // The player given to: PostLoad (0x513ae6) starts on the player's
    // own bar; giving needs another player picked.
    const valid = state.comm_team >= 1 and state.comm_team < sim.economy.max_teams and w.active[@intCast(state.comm_team)];
    if (!valid) state.comm_team = 1;
    const can_give = w.mayGive(1, state.comm_team);

    for ([_][]const u8{ "commTitle", "commPlayerHeading", "commMessageHeading", "commTeamHeading", "commMessageGroup", "commGiveGroup", "commAlliedVictory", "commLatency" }) |l| commLabel(hd, u, panel, l);

    // The bars, one per player slot in the game (commBarPlayer_<slot>).
    const name_c = hd.colour("commBarNameTextColor", .{ 0.1, 0.1, 0.1 });
    const team_c = hd.colour("commBarTeamTextColor", .{ 0.1, 0.1, 0.1 });
    const bars: usize = @intFromFloat(hd.number("commBarNumberOfPlayers") orelse 8);
    var chosen_cbar: ?render.ui.Rect = null;
    for (1..@min(bars + 1, sim.economy.max_teams)) |t| {
        if (!w.active[t]) continue;
        var kb: [32]u8 = undefined;
        const br = hd.rect(std.fmt.bufPrint(&kb, "commBarPlayer_{d}", .{t - 1}) catch continue) orelse continue;
        const cbar = offset(panel, br);
        const team: i32 = @intCast(t);
        if (team == state.comm_team) chosen_cbar = cbar;
        const hid: u32 = 200 + @as(u32, @intCast(t)) * 8;
        commButton(hd, u, cbar, "commBarNameButton", "comm_bar_player", .{ .comm_select = team }, true, false, hid);
        var nb: [32]u8 = undefined;
        if (hd.rect("commBarNameTextArea")) |r| {
            const a = offset(cbar, r);
            hd.text(u, 19, a.x, a.y + (a.h - 19) / 2, .{ name_c[0], name_c[1], name_c[2], 1 }, commPlayerName(team, &nb));
        }
        commButton(hd, u, cbar, "commBarChatButton", "comm_toggle_button", .inert, false, false, hid + 1);
        // Team game: "Team N" where the stance buttons would be.
        if (hd.rect("commBarTeamTextBackgroundArea")) |r| _ = hd.drawSprite(u, spriteKey(hd, "commBarTeamTextBackground", "comm_bar_team"), offset(cbar, r), .{ 1, 1, 1, 1 });
        if (hd.rect("commBarTeamTextArea")) |r| {
            const side: u32 = if (state.skirmish) |sk| (if (t <= sk.players.len) sk.players[t - 1].side else @intCast(t)) else @intCast(t);
            var tb: [32]u8 = undefined;
            const txt = std.fmt.bufPrint(&tb, "{s}{d}", .{ uiString("GUI_POP_COMM_TEAM_PREFIX", "Team "), side }) catch "";
            const a = offset(cbar, r);
            hd.text(u, 19, a.x, a.y + (a.h - 19) / 2, .{ team_c[0], team_c[1], team_c[2], 1 }, txt);
        }
        commButton(hd, u, cbar, "commBarSelectButton", "comm_select_button", .{ .comm_select = team }, true, team == state.comm_team, hid + 2);
    }
    // The indicator from the chosen bar to the give section.
    if (chosen_cbar) |cbar| if (hd.rect("commIndicatorAnchor")) |_| {
        const toks = hd.layout.getFirstList("commIndicatorAnchor");
        if (toks.len >= 2) {
            const ax = panel.x + (armada.odf.parseFloat(toks[0].text) orelse 0);
            const ay = panel.y + (armada.odf.parseFloat(toks[1].text) orelse 0);
            const lw = hd.number("commIndicatorWidth") orelse 4;
            const c = hd.colour("commIndicatorColor", .{ 1, 1, 1 });
            const tint: [4]f32 = .{ c[0], c[1], c[2], 1 };
            const sprite = spriteKey(hd, "commIndicatorSprite", "comm_indicator");
            const cy = cbar.y + cbar.h / 2;
            const x0 = cbar.x + cbar.w;
            _ = hd.drawSprite(u, sprite, .{ .x = x0, .y = cy - lw / 2, .w = @max(ax - x0, 0) + lw / 2, .h = lw }, tint);
            _ = hd.drawSprite(u, sprite, .{ .x = ax - lw / 2, .y = @min(cy, ay), .w = lw, .h = @abs(ay - cy) }, tint);
        }
    };

    // Give: units, then the resources the player's race holds.
    commButton(hd, u, panel, "commGiveUnitsButton", "comm_resource_button", .comm_give_units, can_give and w.allow_give and m.selection.items.len > 0, false, 300);
    const race = w.team_race[1];
    const trade = can_give and w.instant_trade;
    for (comm_resources, 0..) |r, k| {
        const kind: sim.GiveKind = @fromBackingInt(@intCast(k));
        if (!sim.World.raceUses(race, kind)) continue;
        var kb: [64]u8 = undefined;
        const hid: u32 = 310 + @as(u32, @intCast(k)) * 4;
        commButton(hd, u, panel, std.fmt.bufPrint(&kb, "commGive{s}Button", .{r.name}) catch continue, "comm_resource_button", .{ .comm_give = kind }, trade, false, hid);
        commButton(hd, u, panel, std.fmt.bufPrint(&kb, "comm{s}UpButton", .{r.name}) catch continue, "comm_up_button", .{ .comm_step = .{ .kind = kind, .up = true } }, w.instant_trade, false, hid + 1);
        commButton(hd, u, panel, std.fmt.bufPrint(&kb, "comm{s}DownButton", .{r.name}) catch continue, "comm_down_button", .{ .comm_step = .{ .kind = kind, .up = false } }, w.instant_trade, false, hid + 2);
        if (hd.rect(std.fmt.bufPrint(&kb, "comm{s}AmountTextBackgroundArea", .{r.name}) catch continue)) |bg| {
            const bg_name = spriteKey(hd, std.fmt.bufPrint(&kb, "comm{s}AmountTextBackground", .{r.name}) catch continue, "comm_amount_display");
            _ = hd.drawSprite(u, bg_name, offset(panel, bg), .{ 1, 1, 1, 1 });
        }
        if (hd.rect(std.fmt.bufPrint(&kb, "comm{s}AmountTextArea", .{r.name}) catch continue)) |ta| {
            var vb: [16]u8 = undefined;
            const txt = std.fmt.bufPrint(&vb, "{d}", .{state.comm_amounts[k]}) catch "";
            hd.textCentered(u, 24, offset(panel, ta), if (w.instant_trade) .{ 1, 1, 1, 1 } else .{ 0.6, 0.6, 0.6, 1 }, txt);
        }
    }

    // Chat to all, allies, enemies or one player: network only.
    for ([_][]const u8{ "commMessageAllButton", "commMessageAlliesButton", "commMessageEnemiesButton", "commMessagePrivateButton" }, 0..) |b, k|
        commButton(hd, u, panel, b, "comm_generic_button", .inert, false, false, 330 + @as(u32, @intCast(k)));
    // The allied victory and latency toggles exist only in network games
    // (PostLoad skips them when Transport::IsInstantAction); their labels
    // stay.
    commButton(hd, u, panel, "commOkayButton", "comm_generic_button", .comm, true, false, 342);
}
