//! Tooltips.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sokol = @import("sokol");
const sapp = sokol.app;
const armada = @import("armada");
const render = @import("render");
const math = armada.math;
const sim = armada.sim;
const state = &@import("state.zig").state;
const MapState = @import("state.zig").MapState;
const fovy = @import("camera.zig").fovy;
const hudButtonAt = @import("hud.zig").hudButtonAt;
const pickShip = @import("input.zig").pickShip;
const project = @import("draw.zig").project;
const seenNow = @import("draw.zig").seenNow;
const viewProjection = @import("camera.zig").viewProjection;

/// Seconds the mouse has been on element `id` (0 when `hot` is false).
/// Call once per frame per element.
pub fn hoverTime(id: u32, hot: bool) f32 {
    if (!hot) {
        if (state.hover_id == id) state.hover_id = 0;
        return 0;
    }
    if (state.hover_id != id) {
        state.hover_id = id;
        state.hover_since = state.time;
    }
    return state.time - state.hover_since;
}

/// The game's tooltip delay in seconds (tooltipDelay, default 0.5).
pub fn tooltipDelay(hd: *const render.hud.Hud) f32 {
    return hd.number("tooltipDelay") orelse 0.5;
}

/// Button tint: colorNormal, or colorMouseOver when `hot` (button.odf).
pub fn buttonTint(hot: bool) [4]f32 {
    return buttonColours()[@intFromBool(hot)];
}

/// The tint of a button that is on (a toggle that is lit, an order
/// waiting for its target): colorActive (button.odf; StandardButton::
/// Render 0x50b7c0 uses it for button state 2, before mouse over).
pub fn activeTint() [4]f32 {
    return buttonColours()[2];
}

fn buttonColours() [3][4]f32 {
    if (state.button_colours == null) {
        var c: [3][4]f32 = .{ .{ 0.6, 0.6976, 0.67, 1 }, .{ 0.8398, 0.6836, 0.5156, 1 }, .{ 1, 0.9219, 0.5585, 1 } };
        if (state.odfs.resolve(state.gpa, "button")) |obj_const| {
            var obj = obj_const;
            defer armada.odf.deinitObject(&obj, state.gpa);
            for ([_][]const u8{ "colorNormal", "colorMouseOver", "colorActive" }, 0..) |key, i| {
                const toks = obj.getList(key);
                if (toks.len >= 3) for (0..3) |k| {
                    c[i][k] = armada.odf.parseFloat(toks[k].text) orelse c[i][k];
                };
            }
        } else |_| {}
        state.button_colours = c;
    }
    return state.button_colours.?;
}

/// A button's tooltip string keys: `tooltip`, `verboseTooltip` (command
/// ODFs: `verbose`) and `hotkeyLabel` (build items and special weapons).
pub const TipKeys = struct { tip: []const u8 = "", verbose: []const u8 = "", hotkey: []const u8 = "" };

pub fn tipAllocator() Allocator {
    if (state.tip_arena == null) state.tip_arena = .init(state.gpa);
    return state.tip_arena.?.allocator();
}

pub fn freeTipCache() void {
    if (state.tip_arena) |*a| a.deinit();
    state.tip_arena = null;
    state.tip_cache = .empty;
}

/// A tech tree item's name (TechnologyTree::mComputeTechInfo 0x499c50):
/// the ODF's `unitName`, a weapon's `wpnName`, localised; the ODF name
/// without one. Read once (the tooltip cache).
pub fn techItemName(odf_name: []const u8) []const u8 {
    const name = if (std.ascii.endsWithIgnoreCase(odf_name, ".odf")) odf_name[0 .. odf_name.len - 4] else odf_name;
    var kb: [80]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "name:{s}", .{name}) catch return name;
    if (state.tip_cache.get(key)) |k| return uiString(k.tip, k.tip);
    var found: []const u8 = name;
    if (state.odfs.resolve(state.gpa, name)) |obj_const| {
        var obj = obj_const;
        defer armada.odf.deinitObject(&obj, state.gpa);
        if (obj.getString("unitName") orelse obj.getString("wpnName")) |v| if (v.len > 0) {
            found = v;
        };
        found = tipAllocator().dupe(u8, found) catch name;
    } else |_| {
        found = tipAllocator().dupe(u8, name) catch name;
    }
    const owned = tipAllocator().dupe(u8, key) catch return found;
    state.tip_cache.put(tipAllocator(), owned, .{ .tip = found }) catch {};
    return uiString(found, found);
}

/// An ODF's tooltip keys, read once.
pub fn odfTipKeys(name: []const u8) TipKeys {
    if (state.tip_cache.get(name)) |k| return k;
    var keys: TipKeys = .{};
    if (state.odfs.resolve(state.gpa, name)) |obj_const| {
        var obj = obj_const;
        defer armada.odf.deinitObject(&obj, state.gpa);
        const dup = struct {
            pub fn f(s: ?[]const u8) []const u8 {
                return tipAllocator().dupe(u8, s orelse return "") catch "";
            }
        }.f;
        keys = .{
            .tip = dup(obj.getString("tooltip")),
            .verbose = dup(obj.getString("verboseTooltip") orelse obj.getString("verbose")),
            .hotkey = dup(obj.getString("hotkeyLabel")),
        };
    } else |_| {}
    const owned = tipAllocator().dupe(u8, name) catch return keys;
    state.tip_cache.put(tipAllocator(), owned, keys) catch {};
    return keys;
}

/// The command ODF whose `buttonName` is the palette sprite's (b_<name>),
/// from allcommands.odf's commandNames and the formation buttons; the
/// menu buttons have the ControlButton's own strings.
pub fn commandTipKeys(sprite: []const u8) TipKeys {
    if (sprite.len < 3) return .{};
    const name = sprite[2..];
    const menus = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "order", "GUI_CP_ORDER_TOOLTIP", "GUI_CP_ORDER_VTOOLTIP" },
        .{ "build", "GUI_CP_BUILD_TOOLTIP", "GUI_CP_BUILD_VTOOLTIP" },
        .{ "aiMenu", "GUI_CP_AI_MENU_TOOLTIP", "GUI_CP_AI_MENU_VTOOLTIP" },
        .{ "trade", "GUI_CP_TRADE_MENU_TOOLTIP", "GUI_CP_TRADE_MENU_VTOOLTIP" },
        .{ "back", "GUI_CP_BACK_TOOLTIP", "GUI_CP_BACK_VTOOLTIP" },
        .{ "form", "GUI_CP_SET_FORMATION_TOOLTIP", "GUI_CP_SET_FORMATION_VTOOLTIP" },
    };
    for (menus) |mn| if (std.mem.eql(u8, name, mn[0])) return .{ .tip = mn[1], .verbose = mn[2] };
    var kb: [48]u8 = undefined;
    const cache_key = std.fmt.bufPrint(&kb, "cmd:{s}", .{name}) catch return .{};
    if (state.tip_cache.get(cache_key)) |k| return k;
    var found: TipKeys = .{};
    var files: std.ArrayList([]const u8) = .empty;
    defer {
        for (files.items) |f| state.gpa.free(f);
        files.deinit(state.gpa);
    }
    if (state.odfs.resolve(state.gpa, "allcommands")) |obj_const| {
        var obj = obj_const;
        defer armada.odf.deinitObject(&obj, state.gpa);
        for (obj.getList("commandNames")) |t| files.append(state.gpa, state.gpa.dupe(u8, std.mem.trim(u8, t.text, "\"")) catch continue) catch {};
    } else |_| {}
    for ([_][]const u8{ "form1", "form2", "form3", "form4", "formx", "formwall", "fclover", "fcircle", "farrow", "move" }) |f|
        files.append(state.gpa, state.gpa.dupe(u8, f) catch continue) catch {};
    for (files.items) |file| {
        const stem = if (std.mem.lastIndexOfScalar(u8, file, '.')) |d| file[0..d] else file;
        const obj_const = state.odfs.resolve(state.gpa, stem) catch continue;
        var obj = obj_const;
        defer armada.odf.deinitObject(&obj, state.gpa);
        const bn = obj.getString("buttonName") orelse continue;
        if (!std.ascii.eqlIgnoreCase(bn, name)) continue;
        found = odfTipKeys(stem);
        break;
    }
    const owned = tipAllocator().dupe(u8, cache_key) catch return found;
    state.tip_cache.put(tipAllocator(), owned, found) catch {};
    return found;
}

/// The object under the mouse for tooltips (DisplayInterface::TooltipOn):
/// a pickable object, else a nebula (Nebula::IgnoreTooltipInterface is
/// false, though nebulae cannot be clicked).
pub fn tooltipObject(m: *const MapState) ?usize {
    if (!state.mouse_in or state.dragging != .none) return null;
    if (hudButtonAt(state.mouse[0], state.mouse[1]) != null) return null;
    if (pickShip(m)) |i| return m.placed.items[i].entity;
    const w = sapp.widthf();
    const h = sapp.heightf();
    const vp = viewProjection(w, h);
    const focal = h / 2 / @tan(fovy / 2);
    var best: ?usize = null;
    var best_depth: f32 = std.math.inf(f32);
    for (m.nebulae) |nb| {
        if (!seenNow(m, nb.entity)) continue;
        const s = project(vp, nb.position, w, h) orelse continue;
        const r = nb.radius * focal / s.depth;
        const dx = s.x - state.mouse[0];
        const dy = s.y - state.mouse[1];
        if (dx * dx + dy * dy <= r * r and s.depth < best_depth) {
            best = nb.entity;
            best_depth = s.depth;
        }
    }
    return best;
}

/// SelectionDisplay::GetTooltip / GetVerboseTooltip (0x5098f0, 0x509a00)
/// for the object under the mouse. Short: a named craft's
/// "<name> <GUI_CP_CLASS_SEPARATE> <unitName>", anything else its ODF
/// `tooltip` (its name without one). Verbose: the same first part, then
/// "<GUI_CP_TOOLTIP_SEPARATE>" and the ODF's `verboseTooltip` on the next
/// line.
pub fn drawObjectTooltip(m: *const MapState, hd: *render.hud.Hud, u: *const render.ui.Ui) void {
    const index = tooltipObject(m) orelse {
        _ = hoverTime(5, false);
        return;
    };
    const e = &m.world.entities.items[index];
    const t = e.object_type orelse return;
    const hover = hoverTime(@intCast(100000 + index), true);
    const keys = odfTipKeys(e.odf);
    const class = if (t.unit_name.len > 0) uiString(t.unit_name, t.unit_name) else e.odf;
    const name = sim.shipName(e);
    var sb: [256]u8 = undefined;
    const first = if (name.len > 0)
        std.fmt.bufPrint(&sb, "{s} {s} {s}", .{ uiString(name, name), uiString("GUI_CP_CLASS_SEPARATE", "-"), class }) catch class
    else if (keys.tip.len > 0) uiString(keys.tip, class) else class;
    var vb: [256]u8 = undefined;
    var verbose: [2][]const u8 = undefined;
    var nv: usize = 0;
    if (keys.verbose.len > 0) {
        verbose[0] = std.fmt.bufPrint(&vb, "{s}{s}", .{ first, uiString("GUI_CP_TOOLTIP_SEPARATE", ":") }) catch first;
        verbose[1] = uiString(keys.verbose, "");
        nv = 2;
    }
    showTooltip(hd, u, hover, &.{first}, verbose[0..nv]);
}

/// The game's verbose tooltip delay (verboseTooltipDelay, default 3 s).
pub fn verboseDelay(hd: *const render.hud.Hud) f32 {
    return hd.number("verboseTooltipDelay") orelse 3;
}

/// CursorInterface::DoTooltip and Render: nothing before the tooltip
/// delay or with Help's tooltips off; with Help's first state the short
/// tooltip, replaced by the verbose one from the verbose delay on; with
/// its second state the short one at the mouse and the verbose one in
/// the frame at once.
pub fn showTooltip(hd: *render.hud.Hud, u: *const render.ui.Ui, hover: f32, short: []const []const u8, verbose: []const []const u8) void {
    if (state.tooltip_mode == 2 or hover < tooltipDelay(hd)) return;
    if (state.tooltip_mode == 0) {
        if (verbose.len > 0 and hover >= verboseDelay(hd)) drawTooltip(hd, u, verbose) else drawTooltip(hd, u, short);
        return;
    }
    drawTooltip(hd, u, short);
    if (verbose.len > 0) drawVerboseFrame(hd, u, verbose);
}

/// `lines` word-wrapped into `width`, as slices of them.
pub fn wrapLines(hd: *const render.hud.Hud, size: f32, width: f32, lines: []const []const u8, out: [][]const u8) usize {
    var n: usize = 0;
    for (lines) |line| {
        var rest = std.mem.trim(u8, line, " \t");
        if (rest.len == 0 and n < out.len) {
            out[n] = "";
            n += 1;
        }
        while (rest.len > 0 and n < out.len) {
            var cut = rest.len;
            if (hd.textWidth(size, rest) > width) {
                cut = 0;
                var i: usize = 0;
                while (i < rest.len) : (i += 1) if (rest[i] == ' ') {
                    if (hd.textWidth(size, rest[0..i]) > width) break;
                    cut = i;
                };
                if (cut == 0) cut = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
            }
            out[n] = rest[0..cut];
            n += 1;
            rest = std.mem.trimStart(u8, rest[cut..], " ");
        }
    }
    return n;
}

/// The Help button's verbose frame (mDrawFramingElement 0x505720): the
/// text 290 wide at frameLocation, framed by the race's tooltipFrame*
/// pieces over a half-clear tooltip background; it stays by the
/// screen's left side.
pub fn drawVerboseFrame(hd: *render.hud.Hud, u: *const render.ui.Ui, lines: []const []const u8) void {
    const size: f32 = 19;
    const line_h = size * 1.2;
    var wrapped: [32][]const u8 = undefined;
    const n = wrapLines(hd, size, 290, lines, &wrapped);
    if (n == 0) return;
    const at = hd.rect("frameLocation") orelse render.ui.Rect{ .x = 2, .y = 790, .w = 0, .h = 0 };
    const edge: f32 = 20;
    const side: f32 = 26;
    const w: f32 = 350;
    const h = @as(f32, @floatFromInt(n)) * line_h + 2 * edge;
    const x = at.x;
    const y = at.y - h;
    const ui_mut: *render.ui.Ui = @constCast(u);
    const saved = ui_mut.anchor_count;
    defer ui_mut.anchor_count = saved;
    if (ui_mut.anchor_count < ui_mut.anchors.len) {
        ui_mut.anchors[ui_mut.anchor_count] = .{ .rect = .{ .x = x, .y = y, .w = w, .h = h }, .side = .left };
        ui_mut.anchor_count += 1;
    }
    const bg = hd.colour("tooltipBackgroundColor", .{ 0.44, 0.04, 0.04 });
    const fg = hd.colour("tooltipTextColor", .{ 1, 1, 1 });
    const p0 = u.toWindow(x, y);
    u.fillWindow(&hd.white, p0[0], p0[1], w * u.scale, h * u.scale, .{ bg[0], bg[1], bg[2], 0.5 });
    const white: [4]f32 = .{ 1, 1, 1, 1 };
    _ = hd.drawSprite(u, "tooltipFrameTop.0", .{ .x = x, .y = y, .w = w / 2, .h = edge }, white);
    _ = hd.drawSprite(u, "tooltipFrameTop.1", .{ .x = x + w / 2, .y = y, .w = w / 2, .h = edge }, white);
    _ = hd.drawSprite(u, "tooltipFrameBottom.0", .{ .x = x, .y = y + h - edge, .w = w / 2, .h = edge }, white);
    _ = hd.drawSprite(u, "tooltipFrameBottom.1", .{ .x = x + w / 2, .y = y + h - edge, .w = w / 2, .h = edge }, white);
    _ = hd.drawSprite(u, "tooltipFrameLeft", .{ .x = x, .y = y + edge, .w = side, .h = h - 2 * edge }, white);
    _ = hd.drawSprite(u, "tooltipFrameRight", .{ .x = x + w - side, .y = y + edge, .w = side, .h = h - 2 * edge }, white);
    for (wrapped[0..n], 0..) |l, i| hd.text(u, size, x + (w - 290) / 2, y + edge + @as(f32, @floatFromInt(i)) * line_h, .{ fg[0], fg[1], fg[2], 1 }, l);
}

/// A tooltip box at the mouse (tooltipBackgroundColor/tooltipTextColor),
/// its lines wrapped at 550 (mDrawTooltip's width).
pub fn drawTooltip(hd: *render.hud.Hud, u: *const render.ui.Ui, lines_in: []const []const u8) void {
    if (lines_in.len == 0 or state.tooltip_mode == 2) return;
    const size: f32 = 19;
    var wrapped: [32][]const u8 = undefined;
    const lines = wrapped[0..wrapLines(hd, size, 550, lines_in, &wrapped)];
    if (lines.len == 0) return;
    var tw: f32 = 0;
    for (lines) |l| tw = @max(tw, hd.textWidth(size, l));
    tw += 16;
    const th = @as(f32, @floatFromInt(lines.len)) * size * 1.2 + 8;
    // The mouse in virtual-screen coordinates; the box below and right of
    // the pointer, kept on screen.
    // The box follows the pointer in plain 4:3 coordinates (no panel
    // anchoring), so box and text stay together.
    const saved = state.hud_ui.anchor_count;
    state.hud_ui.anchor_count = 0;
    defer state.hud_ui.anchor_count = saved;
    const mx = (state.mouse[0] - u.offset[0]) / u.scale;
    const my = (state.mouse[1] - u.offset[1]) / u.scale;
    const x = @min(mx + 16, hd.screen[0] - tw);
    const y = if (my + 24 + th > hd.screen[1]) my - th - 4 else my + 24;
    const bg = hd.colour("tooltipBackgroundColor", .{ 0.44, 0.04, 0.04 });
    const fg = hd.colour("tooltipTextColor", .{ 1, 1, 1 });
    const p0 = u.toWindow(x, y);
    u.fillWindow(&hd.white, p0[0], p0[1], tw * u.scale, th * u.scale, .{ bg[0], bg[1], bg[2], 0.9 });
    for (lines, 0..) |l, i| hd.text(u, size, x + 8, y + 4 + @as(f32, @floatFromInt(i)) * size * 1.2, .{ fg[0], fg[1], fg[2], 1 }, l);
}

/// A localized interface text (Dynamic_Localized_Strings.h), else `fallback`.
pub fn uiString(key: []const u8, fallback: []const u8) []const u8 {
    if (state.mission) |run| if (run.assets) |a| {
        const v = a.strings.get(key);
        if (v.len > 0 and !std.mem.eql(u8, v, key)) return v;
    };
    if (state.ui_strings == null) state.ui_strings = armada.script.assets.Assets.init(state.gpa, state.io, state.install.dir) catch null;
    const a = state.ui_strings orelse return fallback;
    const v = a.strings.get(key);
    return if (v.len > 0 and !std.mem.eql(u8, v, key)) v else fallback;
}

/// Draws `text` word-wrapped into `width` from (x, y) (virtual screen);
/// returns the y below it.
pub fn wrapText(hd: *render.hud.Hud, u: *const render.ui.Ui, size: f32, x: f32, y0: f32, width: f32, color: [4]f32, text: []const u8) f32 {
    var y = y0;
    const line_h = size * 1.25;
    var rest = std.mem.trim(u8, text, " \t");
    while (rest.len > 0) {
        var cut = rest.len;
        if (hd.textWidth(size, rest) > width) {
            // The longest run of words that fits.
            cut = 0;
            var i: usize = 0;
            while (i < rest.len) : (i += 1) if (rest[i] == ' ') {
                if (hd.textWidth(size, rest[0..i]) > width) break;
                cut = i;
            };
            if (cut == 0) cut = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
        }
        hd.text(u, size, x, y, color, rest[0..cut]);
        y += line_h;
        rest = std.mem.trimStart(u8, rest[cut..], " ");
    }
    return y;
}
