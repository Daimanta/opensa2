//! Input: picking and clicking objects, move and attack orders, hotkeys, the event callback.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sokol = @import("sokol");
const sapp = sokol.app;
const sdtx = sokol.debugtext;
const armada = @import("armada");
const render = @import("render");
const math = armada.math;
const sim = armada.sim;
const build_options = @import("build_options");
const state = &@import("state.zig").state;
const link = &@import("link.zig").link;
const MapState = @import("state.zig").MapState;
const PaletteItem = @import("hud.zig").PaletteItem;
const PaletteMenu = @import("state.zig").PaletteMenu;
const SelectKind = @import("select.zig").SelectKind;
const announce = @import("sound.zig").announce;
const applyOverview = @import("camera.zig").applyOverview;
const clampToMap = @import("camera.zig").clampToMap;
const boxSelect = @import("select.zig").boxSelect;
const buildShown = @import("build.zig").buildShown;
const cancelBuild = @import("build.zig").cancelBuild;
const centerPlayer = @import("camera.zig").centerPlayer;
const chatEvent = @import("chat.zig").chatEvent;
const clearFromGroups = @import("select.zig").clearFromGroups;
const currentFormation = @import("select.zig").currentFormation;
const double_click_time = @import("select.zig").double_click_time;
const focusNextSelected = @import("select.zig").focusNextSelected;
const fovy = @import("camera.zig").fovy;
const groupKey = @import("select.zig").groupKey;
const portraitClick = @import("select.zig").portraitClick;
const holdCameraKey = @import("camera.zig").holdCameraKey;
const hudButtonAt = @import("hud.zig").hudButtonAt;
const hudClick = @import("hud.zig").hudClick;
const loadMap = @import("setup.zig").loadMap;
const minimapArea = @import("minimap.zig").minimapArea;
const minimapOrder = @import("minimap.zig").minimapOrder;
const modelRadius = @import("models.zig").modelRadius;
const ownMovers = @import("select.zig").ownMovers;
const ownSelected = @import("select.zig").ownSelected;
const paletteItems = @import("hud.zig").paletteItems;
const panOverview = @import("camera.zig").panOverview;
const pendingOrder = @import("hud.zig").pendingOrder;
const placedPosition = @import("models.zig").placedPosition;
const placementSpot = @import("build.zig").placementSpot;
const project = @import("draw.zig").project;
const resetCamera = @import("camera.zig").resetCamera;
const seenNow = @import("draw.zig").seenNow;
const selectNext = @import("select.zig").selectNext;
const selectOnscreen = @import("select.zig").selectOnscreen;
const selectTeam = @import("select.zig").selectTeam;
const toRender = @import("frame.zig").toRender;
const useSpecial = @import("build.zig").useSpecial;
const viewProjection = @import("camera.zig").viewProjection;
const voice = @import("sound.zig").voice;

pub fn onEvent(ev: [*c]const sapp.Event) callconv(.c) void {
    const e = ev.*;
    // Alt (warp orders): from every event's modifiers, and the key itself.
    switch (e.type) {
        .KEY_DOWN, .KEY_UP => if (e.key_code == .LEFT_ALT or e.key_code == .RIGHT_ALT) {
            state.alt = e.type == .KEY_DOWN;
        } else {
            state.alt = (e.modifiers & sapp.modifier_alt) != 0;
        },
        .MOUSE_DOWN, .MOUSE_UP, .MOUSE_MOVE, .MOUSE_SCROLL => state.alt = (e.modifiers & sapp.modifier_alt) != 0,
        .UNFOCUSED => state.alt = false,
        else => {},
    }
    // Shift (the move cursor's height mode), the same way.
    switch (e.type) {
        .KEY_DOWN, .KEY_UP => if (e.key_code == .LEFT_SHIFT or e.key_code == .RIGHT_SHIFT) {
            state.shift_held = e.type == .KEY_DOWN;
        } else {
            state.shift_held = (e.modifiers & sapp.modifier_shift) != 0;
        },
        .MOUSE_DOWN, .MOUSE_UP, .MOUSE_MOVE, .MOUSE_SCROLL => state.shift_held = (e.modifiers & sapp.modifier_shift) != 0,
        .UNFOCUSED => state.shift_held = false,
        else => {},
    }
    if (state.chat != null and chatEvent(&e)) return;
    switch (e.type) {
        .MOUSE_DOWN => {
            state.mouse = .{ e.mouse_x, e.mouse_y };
            // Clicks on the interface do not reach the world.
            // In the left-click interface mode the minimap's buttons swap
            // too (RadarComponent::Simulate): left orders, right moves the
            // camera.
            const swap = state.overview.enabled and link.settings.left_click;
            if (e.mouse_button == .LEFT) if (hudButtonAt(e.mouse_x, e.mouse_y)) |b| {
                if (swap and b.action == .minimap) minimapOrder() else if (b.action == .portrait) {
                    if (state.map) |*mm| portraitClick(mm, b.action.portrait, (e.modifiers & sapp.modifier_shift) != 0);
                } else hudClick(b);
                if (!swap and b.action == .minimap) state.dragging = .minimap;
                return;
            };
            // Right-click on the minimap orders the selection there: at
            // warp, or at impulse with Alt (the reverse of the main view).
            if (e.mouse_button == .RIGHT) if (hudButtonAt(e.mouse_x, e.mouse_y)) |b| {
                if (b.action == .minimap) {
                    if (swap) {
                        minimapCentre();
                        state.dragging = .minimap;
                    } else minimapOrder();
                }
                return;
            };
            const shift = (e.modifiers & sapp.modifier_shift) != 0;
            // Left-drag selects; right-drag rotates; middle (or
            // shift+right) pans.
            state.dragging = switch (e.mouse_button) {
                .LEFT => .none,
                .RIGHT => if (shift) .pan else .rotate,
                else => .pan,
            };
            state.press = .{ .button = e.mouse_button, .x = e.mouse_x, .y = e.mouse_y, .shift = shift, .moved = false, .time = state.time };
        },
        .MOUSE_UP => {
            if (state.press) |p| if (p.button == e.mouse_button) {
                if (!p.moved) {
                    if (!rightHold(p.button, state.time - p.time)) click(p.button, p.shift);
                } else if (p.button == .LEFT) boxSelect(p.x, p.y, e.mouse_x, e.mouse_y, p.shift);
            };
            state.press = null;
            state.dragging = .none;
        },
        .MOUSE_ENTER => state.mouse_in = true,
        .UNFOCUSED => {
            state.mouse_in = false;
            state.scroll_keys = .{};
            state.camera_keys = @splat(.INVALID);
        },
        .KEY_UP => for (&state.camera_keys) |*k| {
            if (k.* == e.key_code) k.* = .INVALID;
        } else switch (e.key_code) {
            .LEFT => state.scroll_keys.left = false,
            .RIGHT => state.scroll_keys.right = false,
            .UP => state.scroll_keys.up = false,
            .DOWN => state.scroll_keys.down = false,
            else => {},
        },
        .MOUSE_LEAVE => {
            state.mouse_in = false;
            state.press = null;
            state.dragging = .none;
        },
        .MOUSE_MOVE => {
            state.mouse = .{ e.mouse_x, e.mouse_y };
            state.mouse_in = true;
            if (state.press) |*p| {
                // A press becomes a drag after a few pixels.
                if (!p.moved and @abs(e.mouse_x - p.x) + @abs(e.mouse_y - p.y) < 5) return;
                p.moved = true;
            }
            switch (state.dragging) {
                // The overhead camera does not turn (pitch follows the zoom,
                // the heading is fixed).
                // In a game right-drag scrolls instead (cOverViewImp::
                // mMouseRightDrag): pixels moved x 2 x FASTSCROLL_COEFFICIENT
                // into the camera's pan, the camera moving with the drag.
                .rotate => if (state.overview.enabled and !state.tactical) {
                    const f = 2 * state.overview.fast;
                    panOverview(e.mouse_dx * f, -e.mouse_dy * f);
                } else state.camera.rotate(e.mouse_dx, e.mouse_dy),
                .pan => state.camera.pan(e.mouse_dx, e.mouse_dy),
                .minimap => minimapCentre(),
                .none => {},
            }
        },
        .MOUSE_SCROLL => if (state.overview.enabled and !state.tactical) {
            state.overview.zoom(e.scroll_y);
            applyOverview();
        } else {
            state.camera.zoom(e.scroll_y);
            // TacticalCamera: zoom 1..20, at zoom x 100 units.
            if (state.tactical) state.camera.distance = std.math.clamp(state.camera.distance, 100, 2000);
        },
        .KEY_DOWN => {
            // The game's hotkeys (Input.map) for what is selected: its
            // orders, build items and special weapons.
            if (state.overview.enabled and !e.key_repeat) if (state.map) |*mm| {
                if (holdCameraKey(e.key_code, e.modifiers)) return;
                if (handleHotkey(mm, e.key_code, e.modifiers)) return;
            };
            const n = state.maps.len;
            const ctrl = (e.modifiers & sapp.modifier_ctrl) != 0;
            const shift = (e.modifiers & sapp.modifier_shift) != 0;
            const alt = (e.modifiers & sapp.modifier_alt) != 0;
            // Developer toggles (-Ddebug builds): Ctrl+Shift with a
            // letter, clear of the game's hotkeys.
            const dev = build_options.debug and ctrl and shift and !alt;
            switch (e.key_code) {
                // In a game the arrow keys scroll; in the viewer they
                // switch maps.
                .RIGHT => if (state.overview.enabled) {
                    state.scroll_keys.right = true;
                } else loadMap((state.index + 1) % n),
                .LEFT => if (state.overview.enabled) {
                    state.scroll_keys.left = true;
                } else loadMap((state.index + n - 1) % n),
                .UP => state.scroll_keys.up = true,
                .DOWN => state.scroll_keys.down = true,
                // Viewer toggles and debug overlays: `-Ddebug` builds only
                // (the game has none of them).
                .M => if (dev) {
                    state.show_models = !state.show_models;
                },
                .P => if (dev) {
                    state.show_paths = !state.show_paths;
                },
                .K => if (dev) {
                    state.show_markers = !state.show_markers;
                },
                .S => if (dev) {
                    state.show_sprites = !state.show_sprites;
                },
                .B => if (dev) {
                    state.show_sky = !state.show_sky;
                },
                .A => if (dev) {
                    state.animate = !state.animate;
                } else if (ctrl and !shift and !alt) selectTeam(1),
                .H => if (dev) {
                    state.show_help = !state.show_help;
                },
                .D => if (dev) {
                    state.show_debug = !state.show_debug;
                },
                // objectives_toggle: Alt+O.
                .O => if (alt and !ctrl and !shift) {
                    state.show_objectives = !state.show_objectives;
                },
                // reset_view: Ctrl+V.
                .V => if (ctrl and !shift and !alt) resetCamera(),
                // toggle_tactical: Caps Lock.
                .CAPS_LOCK => if (state.overview.enabled and !ctrl and !shift and !alt) hudClick(.{ .x = 0, .y = 0, .w = 0, .h = 0, .action = .toggle_view }),
                // Space skips a mission cutscene (Input.map:
                // cineractiveCancel) and does nothing else in a mission;
                // the game pauses on the Pause key (pauseGame). A second
                // press or a held key used to pause the game silently
                // just after a skip, and the mission seemed to hang.
                .SPACE => if (state.mission) |run| {
                    if (run.game.presentation.cineractive and !e.key_repeat) run.mission.cancelCineractive();
                } else if (!e.key_repeat) {
                    state.paused = !state.paused;
                },
                .PAUSE => if (!e.key_repeat) {
                    state.paused = !state.paused;
                },
                ._0, ._1, ._2, ._3, ._4, ._5, ._6, ._7, ._8, ._9 => {
                    const k: u8 = @intCast(@backingInt(e.key_code) - @backingInt(sapp.Keycode._0));
                    // In a game the digits are the control groups
                    // (group_select_0-9); the viewer keeps its build and
                    // special-weapon shortcuts.
                    if (state.overview.enabled) {
                        groupKey(k, e.modifiers);
                    } else if (k > 0) {
                        if ((e.modifiers & sapp.modifier_shift) != 0) useSpecial(k - 1) else buildShown(k - 1);
                    }
                },
                .MINUS, .KP_SUBTRACT => if ((e.modifiers & sapp.modifier_ctrl) != 0) clearFromGroups(),
                .BACKSPACE => cancelBuild(),
                // F11 (outside a game, where it is a build hotkey) or
                // Alt+Enter: fullscreen on/off.
                .F11 => if (!state.overview.enabled) sapp.toggleFullscreen(),
                .ENTER, .KP_ENTER => if ((e.modifiers & sapp.modifier_alt) != 0) {
                    sapp.toggleFullscreen();
                } else if (state.mission) |run| {
                    // Enter continues a paused script, else opens the chat
                    // box (where the game's cheat codes are typed).
                    if (run.game.presentation.waiting_for_enter) run.mission.pressEnter() else state.chat = .{};
                } else if (state.skirmish != null) {
                    state.chat = .{};
                },
                .ESCAPE => if (state.mission != null and state.mission.?.game.presentation.cineractive) {
                    state.mission.?.mission.cancelCineractive();
                } else if (link.embedded) {
                    // The host's in-game Options menu (EscapeMenuDlgProc);
                    // the game waits while it is open.
                    link.menu_requested = true;
                } else sapp.requestQuit(),
                else => {},
            }
        },
        else => {},
    }
}

pub fn pickShip(m: *const MapState) ?usize {
    const w = sapp.widthf();
    const h = sapp.heightf();
    const vp = viewProjection(w, h);
    const focal = h / 2 / @tan(fovy / 2);
    var best: ?usize = null;
    var best_score: f32 = std.math.inf(f32);
    for (m.placed.items, 0..) |*p, i| {
        const e = &m.world.entities.items[p.entity];
        // What the fog of war only remembers (an enemy base, a planet
        // seen before) is drawn but cannot be clicked.
        if (!e.alive or !pickable(e) or !seenNow(m, p.entity)) continue;
        const s = project(vp, placedPosition(p), w, h) orelse continue;
        const r = @max(modelRadius(p) * focal / s.depth, 10);
        const dx = s.x - state.mouse[0];
        const dy = s.y - state.mouse[1];
        // Closest to the centre relative to its size, so a ship in front
        // of a big moon or planet still wins near its own centre.
        const score = @sqrt(dx * dx + dy * dy) / r;
        if (score <= 1 and score < best_score) {
            best = i;
            best_score = score;
        }
    }
    return best;
}

/// Scenery (nebulae, backgrounds, asteroid fields, ...) cannot be clicked:
/// its models are large and would swallow clicks meant for space.
/// Wormholes can: right-clicking one sends ships through.
pub fn pickable(e: *const sim.Entity) bool {
    if (e.duty == .land) return false;
    const t = e.object_type orelse return true;
    if (t.resource != null) return true;
    return switch (t.kind) {
        .nebula, .background, .asteroid, .black_hole => false,
        else => true,
    };
}

/// Where the mouse ray meets the horizontal plane at height `y`.
pub fn groundPoint(y: f32) ?math.Vec3 {
    return groundPointAt(state.mouse[0], state.mouse[1], y);
}

/// The camera ray through window point (sx, sy): its direction (from the
/// eye; not normalised).
pub fn mouseRay(sx: f32, sy: f32) math.Vec3 {
    const w = sapp.widthf();
    const h = sapp.heightf();
    const eye = state.camera.eye();
    const forward = math.normalize(math.sub(state.camera.target, eye));
    const right = math.normalize(math.cross(forward, .{ 0, 1, 0 }));
    const up = math.cross(right, forward);
    const t = @tan(fovy / 2);
    const nx = sx / w * 2 - 1;
    const ny = 1 - sy / h * 2;
    return math.add(forward, math.add(math.scale(right, nx * t * w / @max(h, 1)), math.scale(up, ny * t)));
}

/// Updates the 3D move cursor (cOverViewImp::mMainInput 0x521d90).
pub fn updateWhere(m: *MapState) void {
    const eye = state.camera.eye();
    if (state.shift_held and state.press == null) if (state.where) |wp| {
        // A vertical plane through the cursor, facing the camera: the
        // mouse ray's crossing gives the new height, kept within the
        // map's height bounds.
        var f = math.sub(state.camera.target, eye);
        f[1] = 0;
        const len = @sqrt(f[0] * f[0] + f[2] * f[2]);
        if (len > 1e-6) {
            const n: math.Vec3 = .{ f[0] / len, 0, f[2] / len };
            const dir = mouseRay(state.mouse[0], state.mouse[1]);
            const denom = math.dot(n, dir);
            if (@abs(denom) > 1e-6) {
                const s = math.dot(n, math.sub(wp, eye)) / denom;
                if (s > 0) {
                    var y = eye[1] + dir[1] * s;
                    if (m.world.bounds) |b| y = std.math.clamp(y, @min(b[0][1], b[1][1]), @max(b[0][1], b[1][1]));
                    state.where_height = y;
                    state.where = .{ wp[0], y, wp[2] };
                    return;
                }
            }
        }
    };
    if (state.where_mode == 2) {
        var y: f32 = 0;
        var n: f32 = 0;
        for (m.selection.items) |i| if (m.placed.items[i].mobile) {
            y += placedPosition(&m.placed.items[i])[1];
            n += 1;
        };
        if (n > 0) state.where_height = y / n;
    }
    state.where = groundPoint(state.where_height);
}

/// The point at height `y` under window point (sx, sy).
pub fn groundPointAt(sx: f32, sy: f32, y: f32) ?math.Vec3 {
    const eye = state.camera.eye();
    const dir = mouseRay(sx, sy);
    if (@abs(dir[1]) < 1e-6) return null;
    const s = (y - eye[1]) / dir[1];
    if (s <= 0) return null;
    return math.add(eye, math.scale(dir, s));
}

/// cOverViewImp's right-hold state (mMouseRightHold): with units
/// selected, a right press held past the mouse hold level (the setting,
/// profile +0x18 = 0.15 + slider x 0.1 s) is a hold, not a click, so no
/// order is given. (In the popup palette mode the hold opens the palette
/// at the pointer; opensa2 has only the fixed button bar.) The left
/// button's hold state never starts.
pub fn rightHold(button: sapp.Mousebutton, seconds: f32) bool {
    if (button != .RIGHT or !state.overview.enabled) return false;
    const m = &(state.map orelse return false);
    if (m.selection.items.len == 0) return false;
    return seconds > link.settings.mouseHoldLevel();
}

pub fn click(button: sapp.Mousebutton, shift: bool) void {
    if (state.map == null) return;
    const m = &state.map.?;
    // The left-click interface mode (profile +0x24, mNormalModeLeftClick /
    // mNormalModeRightClick): with units selected the left button gives
    // the order the right button gives otherwise, unless it clicks one of
    // the player's own units (which it selects); the right button
    // deselects.
    if (state.overview.enabled and link.settings.left_click and state.targeting == null and state.pending_order == null and state.placing == null) {
        switch (button) {
            .LEFT => if (m.selection.items.len > 0 and !clickedOwnUnit(m)) {
                rightClick(m);
                orderVoice(m);
                return;
            },
            .RIGHT => {
                m.selection.clearRetainingCapacity();
                return;
            },
            else => {},
        }
    }
    if (state.targeting) |n| {
        state.targeting = null;
        if (button == .LEFT) useSpecial(n);
        return;
    }
    if (state.pending_order) |o| {
        state.pending_order = null;
        if (button == .LEFT) pendingOrder(m, o);
        return;
    }
    if (state.placing) |pl| {
        if (button != .LEFT) {
            state.placing = null;
            return;
        }
        const site = groundPoint(0) orelse return;
        // Only on a clear footprint (GameObjectClass::CanPlaceHere), or
        // for a planet base on a planet that can take one; a click
        // elsewhere leaves the station under the mouse.
        if (!placementSpot(m, pl.item, toRender(site)).fits) {
            // The disabled build action (0x4019): CantBuildThere (0x12).
            state.build_message = "cannot build there";
            announce("CantBuildThere", 1, null, m.player_race);
            return;
        }
        state.placing = null;
        m.world.orderConstruct(&state.types, pl.builder, pl.item, toRender(site)) catch |err| {
            state.build_message = switch (err) {
                error.CannotAfford => "cannot afford that",
                error.Locked => "requirements not met (tech tree)",
                error.Busy => "construction ship is busy",
                error.NotBuildable => "cannot build that",
                error.NotAConstructor => "not a construction ship",
                error.OutOfMemory => "out of memory",
            };
            return;
        };
        state.build_message = "";
        return;
    }
    switch (button) {
        .LEFT => {
            // cOverViewImp::mNormalModeInput: a double click on an object
            // selects every one of its kind on screen (mSelectOnscreen).
            if (pickShip(m)) |i| {
                const double = m.last_click != null and m.last_click.? == i and state.time - m.last_click_time < double_click_time;
                m.last_click = i;
                m.last_click_time = state.time;
                if (double) {
                    selectOnscreen(m, i, shift);
                    return;
                }
            } else m.last_click = null;
            if (!shift) m.selection.clearRetainingCapacity();
            if (pickShip(m)) |i| {
                if (std.mem.indexOfScalar(usize, m.selection.items, i)) |k| {
                    if (shift) _ = m.selection.swapRemove(k);
                } else {
                    m.selection.append(state.gpa, i) catch {};
                    voice(m, i, .select);
                }
            }
        },
        .RIGHT => {
            rightClick(m);
            orderVoice(m);
        },
        else => {},
    }
}

/// Centres the camera on the minimap point under the pointer.
pub fn minimapCentre() void {
    const m = &(state.map orelse return);
    const r = minimapArea() orelse return;
    // Dragged off the minimap: its nearest edge.
    const fx = std.math.clamp((state.mouse[0] - r.x) / r.w, 0, 1);
    const fy = std.math.clamp((state.mouse[1] - r.y) / r.h, 0, 1);
    state.camera.target = clampToMap(m, .{ m.center[0] - m.radius + fx * m.radius * 2, 0, m.center[2] - m.radius + fy * m.radius * 2 });
}

/// Whether the pointer is on one of the player's own units.
pub fn clickedOwnUnit(m: *MapState) bool {
    const i = pickShip(m) orelse return false;
    return m.world.entities.items[m.placed.items[i].entity].team == 1;
}

/// A selected repair ship with the pointer on another of the player's or
/// an ally's crafts.
pub const MendPick = struct {
    /// The repair ship (index into `placed`) that speaks.
    mender: usize,
    target: u32,
    station: bool,
    /// It needs repair; otherwise the order is refused.
    can: bool,

    pub fn speak(self: MendPick, m: *MapState) void {
        if (self.can) voice(m, self.mender, if (self.station) .mend_station else .mend_ship);
    }
};

pub fn mendPick(m: *MapState) ?MendPick {
    const picked = pickShip(m) orelse return null;
    const te = &m.world.entities.items[m.placed.items[picked].entity];
    const tt = te.object_type orelse return null;
    const station = sim.types.isStation(tt.kind);
    if (!station and tt.kind != .ship) return null;
    if (!m.world.friends(1, te.team)) return null;
    for (m.selection.items) |sel| {
        if (sel == picked) continue;
        const e = &m.world.entities.items[m.placed.items[sel].entity];
        if (!isMender(e)) continue;
        return .{ .mender = sel, .target = te.id, .station = station, .can = m.world.canMend(e, te) };
    }
    return null;
}

fn isMender(e: *const sim.Entity) bool {
    const t = e.object_type orelse return false;
    return e.team == 1 and e.complete() and t.repair_rate > 0;
}

/// The selection's answer to a right-click order.
fn orderVoice(m: *MapState) void {
    if (m.selection.items.len == 0) return;
    if (!state.alt) if (mendPick(m)) |mp| return mp.speak(m);
    voice(m, m.selection.items[0], if (pickShip(m) != null) .attack else .move);
}

/// Right-click on an object: freighters mine a moon, repair ships repair
/// a friend, armed objects attack anything not on their team; everything
/// else (and right-clicks on empty
/// space) moves there.
pub fn rightClick(m: *MapState) void {
    var movers: std.ArrayList(usize) = .empty;
    defer movers.deinit(state.gpa);
    // Alt: everything that can move warps to the point.
    if (state.alt) {
        for (m.selection.items) |sel| if (m.placed.items[sel].mobile and m.world.entities.items[m.placed.items[sel].entity].team == 1) {
            movers.append(state.gpa, sel) catch return;
        };
        orderMove(m, movers.items, true);
        return;
    }
    const picked = pickShip(m);
    // On a trading station: selected cargo ships trade with it.
    if (picked) |i| {
        const te = m.world.entities.items[m.placed.items[i].entity];
        if (te.object_type != null and te.object_type.?.kind == .trading_station) {
            var any = false;
            for (ownSelected(m)) |id| if (m.world.get(id)) |c| if (c.object_type) |ct| if (ct.cargo_ship) {
                m.world.orderTrade(id, te.id);
                any = true;
            };
            if (any) return;
        }
    }
    // On a linked wormhole: through it.
    if (picked) |i| {
        const we = m.world.entities.items[m.placed.items[i].entity];
        if (we.object_type != null and we.object_type.?.kind == .wormhole and we.wormhole_partner != 0) {
            for (ownSelected(m)) |id| m.world.orderWormhole(id, we.id);
            return;
        }
    }
    var attackers: std.ArrayList(usize) = .empty;
    defer attackers.deinit(state.gpa);
    var attack_target: u32 = 0;
    const mend = mendPick(m);
    for (m.selection.items) |sel| {
        const e = m.world.entities.items[m.placed.items[sel].entity];
        if (picked) |i| if (i != sel) {
            const te = m.world.entities.items[m.placed.items[i].entity];
            const tt = te.object_type;
            // A colony ship on a planet: colonise it (Colony::GetAction,
            // AiCommand 38).
            if (tt != null and tt.?.kind == .planet and e.team == 1 and sim.World.colonizeSpecial(&e) != null) {
                if (m.world.canColonize(&e, &te)) m.world.orderColonize(e.id, te.id);
                continue;
            }
            // RepairShip::GetAction (0x4b9320): on a friend, repair it, or
            // the disabled repair action (0x4027) when it needs none.
            if (mend != null and isMender(&e)) {
                if (mend.?.can) m.world.orderMend(e.id, te.id);
                continue;
            }
            const is_moon = tt != null and tt.?.resource != null;
            const is_miner = e.object_type != null and e.object_type.?.miner != null;
            if (is_moon and is_miner) {
                m.world.orderMine(e.id, te.id);
                continue;
            }
            if (!is_moon and e.weapons().len > 0 and sim.World.ownerTeam(&te) != e.team and te.targetable() and sim.World.mayAttack(&e, &te)) {
                attackers.append(state.gpa, sel) catch {};
                attack_target = te.id;
                continue;
            }
        };
        if (m.placed.items[sel].mobile) movers.append(state.gpa, sel) catch return;
    }
    if (attack_target != 0) orderAttackWith(m, attackers.items, attack_target);
    if (mend != null and !mend.?.can and movers.items.len == 0) announce("InvalidAction", 1, null, m.player_race);
    orderMove(m, movers.items, false);
}

/// Orders `movers` (indices into `placed`) to the point under the mouse, in
/// a square grid so the ships do not all end up on one spot.
/// `warp`: the ships go to warp on the way (Alt+right-click).
pub fn orderMove(m: *MapState, movers_list: []const usize, warp: bool) void {
    const movers: struct { items: []const usize } = .{ .items = movers_list };
    const n = movers.items.len;
    if (n == 0) return;
    var spacing: f32 = 0;
    for (movers.items) |i| spacing = @max(spacing, modelRadius(&m.placed.items[i]) * 2.2);
    // The 3D move cursor: its height is what Shift last set.
    updateWhere(m);
    const target = state.where orelse return;
    // The disabled move action (0x4004): BroadcastCommand says
    // InvalidAction (0x24) instead of ordering.
    if (moveRefused(m, movers.items, target)) {
        announce("InvalidAction", 1, null, m.player_race);
        return;
    }
    orderMoveTo(m, movers.items, target, spacing, warp);
}

/// Craft::GetAction (0x4c6ec0) for a point gives the disabled move
/// action (0x4004, cursor c_nomove) when the point is not a valid
/// pathing target (Path_Planner::Is_This_A_Valid_Pathing_Target 0x40d470:
/// outside the map) or the craft may not move (the 8472 mothership while
/// Species' Mothership Movement is off). Here: refused when the point is
/// off the map or no mover may go.
pub fn moveRefused(m: *MapState, movers: []const usize, target: math.Vec3) bool {
    if (movers.len == 0) return false;
    if (m.world.bounds) |b| {
        const x = target[0];
        const z = -target[2];
        if (x < b[0][0] or x > b[1][0] or z < b[0][2] or z > b[1][2]) return true;
    }
    for (movers) |i| if (!m.world.orderLocked(m.world.entities.items[m.placed.items[i].entity].id)) return false;
    return true;
}

/// Attack orders for `sels` on `target`: in formation (not loose) the
/// ships keep their formation while they fight, the first slot leading;
/// otherwise each on its own.
pub fn orderAttackWith(m: *MapState, sels: []const usize, target: u32) void {
    var mobile: [sim.FormationGroup.max]usize = undefined;
    var n: usize = 0;
    for (sels) |sel| {
        if (m.placed.items[sel].mobile and n < mobile.len) {
            mobile[n] = sel;
            n += 1;
        } else m.world.orderAttack(m.world.entities.items[m.placed.items[sel].entity].id, target);
    }
    if (n > 1) if (currentFormation(m, n)) |f| {
        var classes: [sim.FormationGroup.max]u8 = undefined;
        var ids: [sim.FormationGroup.max]u32 = undefined;
        for (mobile[0..n], 0..) |i, k| {
            const e = &m.world.entities.items[m.placed.items[i].entity];
            ids[k] = e.id;
            classes[k] = if (e.object_type) |t| t.ship_type else 0;
        }
        var slot_of: [sim.FormationGroup.max]usize = undefined;
        for (slot_of[0..n], 0..) |*so, k| so.* = k;
        sim.formation.assign(f, classes[0..n], slot_of[0..n]);
        var order: [sim.FormationGroup.max]usize = undefined;
        for (order[0..n], 0..) |*o, k| o.* = k;
        std.mem.sort(usize, order[0..n], &slot_of, struct {
            pub fn lt(so: *const [sim.FormationGroup.max]usize, x: usize, y: usize) bool {
                return so[x] < so[y];
            }
        }.lt);
        var sorted_ids: [sim.FormationGroup.max]u32 = undefined;
        var offsets: [sim.FormationGroup.max][3]f32 = undefined;
        for (order[0..n], 0..) |k, j| {
            sorted_ids[j] = ids[k];
            offsets[j] = sim.formation.local(f, slot_of[k]);
        }
        m.world.orderFormationAttack(sorted_ids[0..n], offsets[0..n], target);
        return;
    };
    for (mobile[0..n]) |sel| m.world.orderAttack(m.world.entities.items[m.placed.items[sel].entity].id, target);
}

/// The cursor for a move with the player's movable selection: `yes`, or
/// c_nomove when the move would be refused.
pub fn moveCursor(m: *MapState, yes: []const u8) []const u8 {
    var movers: std.ArrayList(usize) = .empty;
    defer movers.deinit(state.gpa);
    ownMovers(m, &movers);
    const target = state.where orelse return yes;
    return if (moveRefused(m, movers.items, target)) "c_nomove" else yes;
}

/// Sends `movers` to render point `target` in a square grid `spacing`
/// apart.
pub fn orderMoveTo(m: *MapState, movers_list: []const usize, target: math.Vec3, spacing: f32, warp: bool) void {
    const movers: struct { items: []const usize } = .{ .items = movers_list };
    const n = movers.items.len;
    if (n == 0) return;
    // In formation: slots around the target, facing the way the group
    // travels (from its centre to the target).
    // In formation: the sim forms the group up, moves it at the slowest
    // ship's pace and ends it in the slots; slots go by ship class.
    if (n > 1 and n <= sim.FormationGroup.max) if (currentFormation(m, n)) |f| {
        var classes: [sim.FormationGroup.max]u8 = undefined;
        var ids: [sim.FormationGroup.max]u32 = undefined;
        for (movers.items, 0..) |i, k| {
            const e = &m.world.entities.items[m.placed.items[i].entity];
            ids[k] = e.id;
            classes[k] = if (e.object_type) |t| t.ship_type else 0;
        }
        var slot_of: [sim.FormationGroup.max]usize = undefined;
        for (slot_of[0..n], 0..) |*so, k| so.* = k;
        sim.formation.assign(f, classes[0..n], slot_of[0..n]);
        // Order by slot: the first slot leads.
        var order: [sim.FormationGroup.max]usize = undefined;
        for (order[0..n], 0..) |*o, k| o.* = k;
        std.mem.sort(usize, order[0..n], &slot_of, struct {
            pub fn lt(so: *const [sim.FormationGroup.max]usize, x: usize, y: usize) bool {
                return so[x] < so[y];
            }
        }.lt);
        var sorted_ids: [sim.FormationGroup.max]u32 = undefined;
        var offsets: [sim.FormationGroup.max][3]f32 = undefined;
        for (order[0..n], 0..) |k, j| {
            sorted_ids[j] = ids[k];
            offsets[j] = sim.formation.local(f, slot_of[k]);
        }
        // The target's height: the 3D move cursor's (Shift sets it).
        m.world.orderFormation(sorted_ids[0..n], offsets[0..n], .{ target[0], target[1], -target[2] }, warp);
        return;
    };
    const side: usize = @intFromFloat(@ceil(@sqrt(@as(f32, @floatFromInt(n)))));
    const half = @as(f32, @floatFromInt(side - 1)) / 2;
    for (movers.items, 0..) |i, k| {
        const gx = @as(f32, @floatFromInt(k % side)) - half;
        const gz = @as(f32, @floatFromInt(k / side)) - half;
        const p: math.Vec3 = .{ target[0] + gx * spacing, target[1], target[2] + gz * spacing };
        const e = &m.world.entities.items[m.placed.items[i].entity];
        const to: [3]f32 = .{ p[0], p[1], -p[2] };
        if (warp) m.world.orderWarp(e.id, to) else m.world.order(e.id, to);
    }
}

/// Object type details of the single selected object.
pub fn printSelected(m: *const MapState, placed_index: usize) void {
    const e = m.world.entities.items[m.placed.items[placed_index].entity];
    const t = e.object_type orelse return;
    sdtx.color3f(1, 1, 0.7);
    sdtx.print("{s} ({s})  {s}  team {d}  {t}{s}{s}\n", .{
        if (t.unit_name.len > 0) t.unit_name else e.odf, e.odf,        e.label, e.team, t.kind,
        if (t.ship_class.len > 0) " / " else "",         t.ship_class,
    });
    const pct = struct {
        pub fn f(v: f32, max: f32) f32 {
            return if (max > 0) v / max * 100 else 0;
        }
    }.f;
    sdtx.print("race {s}  shields {d:.0}%  hull {d:.0}%  crew {d:.0}/{d:.0}  (+{d}/s shields)  special {d:.0}  weapons {d}\n", .{
        if (t.race.len > 0) t.race else "-", pct(e.shields, t.max_health), pct(e.health, t.max_health), e.crew, t.costs.crew, t.shield_rate, t.max_special_energy, t.weapon_count,
    });
    if (e.nebula != 0) {
        sdtx.print("in nebula:", .{});
        const fx = [_]struct { u8, []const u8 }{ .{ sim.NebulaFx.weapons, " weapons off" }, .{ sim.NebulaFx.shields, " shields off" }, .{ sim.NebulaFx.sensors, " sensors off" }, .{ sim.NebulaFx.crew, " crew dying" }, .{ sim.NebulaFx.hidden, " hidden" }, .{ sim.NebulaFx.metaphasic, " shields recharging" } };
        for (fx) |f| if (e.nebula & f[0] != 0) sdtx.print("{s}", .{f[1]});
        sdtx.print("\n", .{});
    }
    sdtx.print("systems:", .{});
    const names = [_][]const u8{ "engines", "life support", "weapons", "shield gen", "sensors" };
    for (names, e.systems, t.subsystems, 0..) |n, v, max, k| {
        if (max <= 0) continue;
        const off = e.disabled(@fromBackingInt(@intCast(k)));
        sdtx.print("  {s} {d:.0}/{d:.0}{s}", .{ n, v, max, if (off) " OFFLINE" else "" });
    }
    sdtx.print("\n", .{});
    const c = t.costs;
    sdtx.print("cost: dilithium {d:.0}  metal {d:.0}  latinum {d:.0}  biomatter {d:.0}  crew {d:.0}  officers {d:.0}  build {d:.1} s\n", .{
        c.dilithium, c.metal, c.latinum, c.biomatter, c.crew, c.officers, t.build_time,
    });
    sdtx.print("speed {d:.0}  warp {d:.0}  accel {d}  turn {d} rad/s  now {d:.0}{s}  radius {d:.0}\n", .{ t.movement.max_speed, t.movement.warp_speed, t.movement.accel, t.movement.turn_rate, e.speed, if (e.warping) " WARP" else "", t.radius });
    for (e.weapons(), 0..) |w, i| {
        sdtx.print("  {s:<16} {s:<12} range {d:>4.0}  every {d:.1} s  hp {d}  dmg {d:.0}+-{d:.0}  hit {d:.2}  {s}  reload {d:.1}\n", .{
            if (w.name.len > 0) w.name else w.odf, w.odf,                      w.range,      w.shot_delay,                                    w.hardpoints,
            w.ordnance.damage,                     w.ordnance.damage_variance, w.hit_chance, if (w.ordnance.instant()) "beam" else "torpedo", e.cooldowns[i],
        });
    }
    var sbuf: [sim.max_specials]sim.types.Special = undefined;
    const slist = m.world.specialsOf(&e, &sbuf);
    if (slist.len > 0) {
        sdtx.print("special energy {d:.0}/{d:.0}{s}{s}:", .{ e.special_energy, t.max_special_energy, if (e.cloaked) "  CLOAKED" else "", if (e.held > 0) "  HELD" else "" });
        for (slist, 0..) |sp, i| {
            sdtx.print(" [S+{d}] {s} ({d:.0}){s}", .{ i + 1, if (sp.name.len > 0) sp.name else sp.odf, sp.cost, if (sp.kind == .unsupported) " n/a" else if (sim.types.isPassive(sp.kind)) " always on" else if (e.special_cooldowns[i] > 0) " wait" else "" });
            if (i % 3 == 2) sdtx.print("\n       ", .{});
        }
        sdtx.print("\n", .{});
    }
    if (t.build_items.len > 0) {
        sdtx.print("builds:", .{});
        for (t.build_items, 0..) |item, i| {
            const bt = state.types.get(item) catch continue;
            const locked = !m.world.techAllows(e.team, item);
            if (i < 9) sdtx.print(" [{d}] {s} ({d:.0}d {d:.0}m){s}", .{ i + 1, if (bt.unit_name.len > 0) bt.unit_name else item, bt.costs.dilithium, bt.costs.metal, if (locked) " locked" else "" }) else sdtx.print(" {s}", .{item});
            if (i % 3 == 2) sdtx.print("\n       ", .{});
        }
        sdtx.print("\nqueue:", .{});
        for (e.queue, 0..) |q, i| if (q) |qt| {
            if (i == 0) sdtx.print(" {s} {d:.0}/{d:.0} s", .{ qt.odf, e.build_progress, qt.build_time }) else sdtx.print(", {s}", .{qt.odf});
        };
        sdtx.print("\n", .{});
    }
    if (!e.complete()) sdtx.print("under construction: {d:.0}%\n", .{e.construction * 100});
    if (e.job) |j| sdtx.print("constructing {s}{s}\n", .{ j.object_type.odf, if (j.station == null) " (flying to the site)" else "" });
    if (t.miner) |mi| sdtx.print("mining: {t}  cargo {d:.0}/{d:.0} {t}\n", .{ e.mine_state, e.cargo, mi.capacity[@backingInt(e.cargo_kind)], e.cargo_kind });
    if (t.resource) |res| {
        sdtx.print("left:", .{});
        for (res.amounts, e.left, 0..) |amt, l, k| if (amt > 0) sdtx.print(" {t} {d:.0}", .{ @as(sim.types.Cargo, @fromBackingInt(@intCast(k))), l });
        sdtx.print("{s}  ({d}/s per miner)\n", .{ if (res.infinite) " (infinite)" else "", res.mining_rate });
    }
    if (e.attack) |id| {
        const a = m.world.entities.items[id - 1];
        const at = a.object_type;
        const amax = if (at) |x| x.max_health else 1;
        sdtx.print("attacking {s} ({s}) {s}  shields {d:.0}%  hull {d:.0}%\n", .{ a.odf, a.label, if (e.attack_ordered) "(ordered)" else "(auto)", pct(a.shields, amax), pct(a.health, amax) });
    }
}

/// The command palette in the game's default placement ("A",
/// PopupPaletteImp::mUpdateButtonsAndPosition): staticPaletteWidthA
/// buttons per row from popupPaletteXA; the first row's top is at
/// popupPaletteYA, just above the info panel, and further rows stack
/// upward. Orders for the player's selected units come first, then build
/// items and special weapons, as the game's button sprites.
/// A modifier a binding wants held, not held, or does not mind.
pub const ModRule = enum { any, held, not_held };

/// One Input.map keyboard binding: an action, its key and its modifiers.
pub const Hotkey = struct {
    action: []const u8,
    key: sapp.Keycode,
    ctrl: ModRule = .any,
    shift: ModRule = .any,
    alt: ModRule = .any,

    pub fn matches(self: Hotkey, key: sapp.Keycode, modifiers: u32) bool {
        if (self.key != key) return false;
        const ok = struct {
            pub fn f(rule: ModRule, down: bool) bool {
                return switch (rule) {
                    .any => true,
                    .held => down,
                    .not_held => !down,
                };
            }
        }.f;
        return ok(self.ctrl, modifiers & sapp.modifier_ctrl != 0) and
            ok(self.shift, modifiers & sapp.modifier_shift != 0) and
            ok(self.alt, modifiers & sapp.modifier_alt != 0);
    }
};

/// Input.map's key names. The plain arrows, Home, End and Page keys are
/// the keypad's ("Grey" ones are the cursor block): the alert and
/// autonomy levels sit on the keypad.
pub fn keyFromName(name: []const u8) ?sapp.Keycode {
    if (name.len == 1 and std.ascii.isAlphabetic(name[0])) {
        return @fromBackingInt(@intCast(@backingInt(sapp.Keycode.A) + @as(i32, std.ascii.toUpper(name[0]) - 'A')));
    }
    const digits = [_][]const u8{ "Zero", "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine" };
    for (digits, 0..) |d, i| if (std.mem.eql(u8, name, d)) return @fromBackingInt(@intCast(@backingInt(sapp.Keycode._0) + @as(i32, @intCast(i))));
    if (name.len >= 2 and name[0] == 'F') if (std.fmt.parseInt(u8, name[1..], 10)) |f| {
        if (f >= 1 and f <= 12) return @fromBackingInt(@intCast(@backingInt(sapp.Keycode.F1) + @as(i32, f - 1)));
    } else |_| {};
    const table = [_]struct { []const u8, sapp.Keycode }{
        .{ "BackQuote", .GRAVE_ACCENT },   .{ "BackSlash", .BACKSLASH },        .{ "Backspace", .BACKSPACE },
        .{ "CAPSLock", .CAPS_LOCK },       .{ "Comma", .COMMA },                .{ "Period", .PERIOD },
        .{ "Slash", .SLASH },              .{ "Minus", .MINUS },                .{ "Equal", .EQUAL },
        .{ "LeftBracket", .LEFT_BRACKET }, .{ "RightBracket", .RIGHT_BRACKET }, .{ "Enter", .ENTER },
        .{ "Space", .SPACE },              .{ "Tab", .TAB },                    .{ "Pause", .PAUSE },
        .{ "*Esc", .ESCAPE },              .{ "KeypadEnter", .KP_ENTER },       .{ "Keypad5", .KP_5 },
        .{ "Home", .KP_7 },                .{ "UpArrow", .KP_8 },               .{ "PageUp", .KP_9 },
        .{ "LeftArrow", .KP_4 },           .{ "RightArrow", .KP_6 },            .{ "End", .KP_1 },
        .{ "DownArrow", .KP_2 },           .{ "PageDown", .KP_3 },              .{ "GreyHome", .HOME },
        .{ "GreyEnd", .END },              .{ "GreyInsert", .INSERT },          .{ "GreyDelete", .DELETE },
        .{ "GreyUpArrow", .UP },           .{ "GreyDownArrow", .DOWN },         .{ "GreyLeftArrow", .LEFT },
        .{ "GreyRightArrow", .RIGHT },     .{ "GreyMinus", .KP_SUBTRACT },      .{ "GreyPlus", .KP_ADD },
    };
    for (table) |t| if (std.mem.eql(u8, name, t[0])) return t[1];
    return null;
}

/// Input.map's keyboard bindings with exactly one key besides the
/// modifiers, in file order.
pub fn loadHotkeys(arena: Allocator, io: std.Io, dir: std.Io.Dir) []const Hotkey {
    const text = dir.readFileAlloc(io, "Input.map", arena, .limited(1024 * 1024)) catch return &.{};
    const bindings = armada.inputmap.parse(arena, text) catch return &.{};
    var out: std.ArrayList(Hotkey) = .empty;
    for (bindings) |b| {
        var h: Hotkey = .{ .action = b.action, .key = .INVALID };
        var keys: usize = 0;
        for (b.held) |k| {
            if (std.mem.eql(u8, k, "Control")) h.ctrl = .held else if (std.mem.eql(u8, k, "Shift")) h.shift = .held else if (std.mem.eql(u8, k, "Alt")) h.alt = .held else {
                keys += 1;
                h.key = keyFromName(k) orelse .INVALID;
            }
        }
        for (b.not_held) |k| {
            if (std.mem.eql(u8, k, "Control")) h.ctrl = .not_held else if (std.mem.eql(u8, k, "Shift")) h.shift = .not_held else if (std.mem.eql(u8, k, "Alt")) h.alt = .not_held;
        }
        if (keys != 1 or h.key == .INVALID) continue;
        out.append(arena, h) catch break;
    }
    return out.items;
}

/// The actions bound to `key` (with these modifiers), in file order,
/// each tried until one applies.
pub fn handleHotkey(m: *MapState, key: sapp.Keycode, modifiers: u32) bool {
    for (state.hotkeys) |h| {
        if (!h.matches(key, modifiers)) continue;
        if (hotkeyAction(m, h.action)) return true;
    }
    return false;
}

/// A hotkey's action for the selection: the palette button (any page)
/// with that action, if it can be used, pressed as if clicked. A menu's
/// key on its open page goes back to the root row.
pub fn hotkeyAction(m: *MapState, action: []const u8) bool {
    const toggles = [_]struct { []const u8, PaletteMenu }{
        .{ "toggle_build", .build },           .{ "toggle_orders", .orders }, .{ "toggle_AI", .ai },
        .{ "toggle_formations", .formations }, .{ "toggle_trade", .trade },
    };
    for (toggles) |t| if (std.mem.eql(u8, action, t[0]) and state.palette_menu == t[1]) {
        state.palette_menu = .root;
        return true;
    };
    const picks = [_]struct { []const u8, SelectKind }{
        .{ "select_next_ship", .ship },                       .{ "select_next_combat_ship", .idle_combat },
        .{ "select_next_non_combat_ship", .idle_non_combat }, .{ "select_next_construction_ship", .idle_construction },
        .{ "select_next_trade_station", .trade },
    };
    for (picks) |pk| if (std.mem.eql(u8, action, pk[0])) {
        selectNext(m, pk[1], false);
        return true;
    };
    if (std.mem.eql(u8, action, "focus_next_selected")) {
        focusNextSelected(m);
        return true;
    }
    // switch_camera_shot (Space; cOverViewImp 0x525fa6): the camera to the
    // saved event places in turn, newest first. In a cutscene Space skips
    // it instead.
    if (std.mem.eql(u8, action, "switch_camera_shot")) {
        if (state.mission) |run| if (run.game.presentation.cineractive) return false;
        if (state.event_location_count == 0) return false;
        if (state.event_next >= state.event_location_count) state.event_next = 0;
        state.camera.target = state.event_locations[state.event_next];
        state.event_next += 1;
        return true;
    }
    if (std.mem.eql(u8, action, "center_player")) {
        centerPlayer(m);
        return true;
    }
    if (std.mem.eql(u8, action, "grid_toggle")) {
        const g = &state.overview.grid_mode[@intFromBool(state.tactical)];
        g.* = (g.* + 1) % 3;
        return true;
    }
    // X: the popup palette to the mouse (mProcessKeyboardInput).
    if (std.mem.eql(u8, action, "toggle_popup") and state.palette_popup and m.selection.items.len > 0) {
        state.popup_at = popupAtMouse(&state.hud_ui);
        return true;
    }
    var items: [30]PaletteItem = undefined;
    for ([_]PaletteMenu{ .root, .orders, .ai, .formations, .trade, .build }) |menu| {
        const n = paletteItems(m, menu, &items);
        for (items[0..n]) |*it| {
            if (it.dim or !std.mem.eql(u8, it.hotkey(), action)) continue;
            hudClick(.{ .x = 0, .y = 0, .w = 0, .h = 0, .action = it.action });
            return true;
        }
    }
    return false;
}

/// The mouse on the virtual screen (no panel anchoring), where the popup
/// palette opens.
pub fn popupAtMouse(u: *const render.ui.Ui) [2]f32 {
    return .{ (state.mouse[0] - u.offset[0]) / u.scale, (state.mouse[1] - u.offset[1]) / u.scale };
}
