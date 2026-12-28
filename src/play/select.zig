//! Selection and control groups.

const std = @import("std");
const sokol = @import("sokol");
const sapp = sokol.app;
const armada = @import("armada");
const math = armada.math;
const sim = armada.sim;
const placedIndexOf = @import("models.zig").placedIndexOf;
const state = &@import("state.zig").state;
const FormationChoice = @import("state.zig").FormationChoice;
const MapState = @import("state.zig").MapState;
const placedPosition = @import("models.zig").placedPosition;
const project = @import("draw.zig").project;
const toRender = @import("frame.zig").toRender;
const viewProjection = @import("camera.zig").viewProjection;
const voice = @import("sound.zig").voice;

/// cOverViewImp::mCheckGroupSelect for digit `k`:
/// - Ctrl: bind the selection to group k (mBindGroup); with Shift too,
///   add it instead of replacing the group.
/// - Alone: select the group, its ships or else its stations
///   (mSelectGroup); pressed again within 750 ms, or with Shift, the
///   camera goes to it (mFocusCameraOnShipGroup).
pub fn groupKey(k: u8, modifiers: u32) void {
    const m = &(state.map orelse return);
    const ctrl = (modifiers & sapp.modifier_ctrl) != 0;
    const shift = (modifiers & sapp.modifier_shift) != 0;
    if (ctrl) {
        bindGroup(m, k, !shift);
        return;
    }
    selectGroup(m, k);
    const again = m.last_group == k and state.time - m.last_group_time < 0.75;
    m.last_group = k;
    m.last_group_time = state.time;
    if (shift or again) focusGroup(m, k);
}

pub fn isStationEntity(e: *const sim.Entity) bool {
    const t = e.object_type orelse return false;
    return sim.types.isStation(t.kind);
}

pub fn removeFromGroups(m: *MapState, id: u32) void {
    for (&m.groups) |*mgr| for (mgr) |*g| {
        if (std.mem.indexOfScalar(u32, g.items, id)) |i| _ = g.orderedRemove(i);
    };
}

/// mBindGroup: the group kind follows the first selected (ships, or
/// stations), which must be the player's. Each selected leaves every
/// other group and joins group k (at most 16 when adding), and the
/// Admiral's Log notes it ("Entered Fleet k").
pub fn bindGroup(m: *MapState, k: u8, replace: bool) void {
    if (m.selection.items.len == 0) return;
    const first = &m.world.entities.items[m.placed.items[m.selection.items[0]].entity];
    if (first.team != 1) return;
    const station = isStationEntity(first);
    const g = &m.groups[@intFromBool(station)][k];
    if (replace and !station) {
        for (g.items) |id| if (m.world.get(id)) |o| {
            o.fleet = null;
        };
        g.clearRetainingCapacity();
    }
    for (m.selection.items) |i| {
        const e = &m.world.entities.items[m.placed.items[i].entity];
        removeFromGroups(m, e.id);
        if (!replace or station) if (g.items.len >= 16) continue;
        g.append(state.gpa, e.id) catch continue;
        e.fleet = k;
        m.world.log.enteredFleet(state.gpa, e.id, k, m.world.tick);
    }
}

/// mSelectGroup: the group's living members become the selection.
pub fn selectGroup(m: *MapState, k: u8) void {
    const g = if (m.groups[0][k].items.len > 0) &m.groups[0][k] else &m.groups[1][k];
    m.selection.clearRetainingCapacity();
    for (g.items) |id| {
        const e = m.world.get(id) orelse continue;
        if (!e.alive) continue;
        for (m.placed.items, 0..) |p, i| if (p.entity == id - 1) {
            m.selection.append(state.gpa, i) catch {};
            break;
        };
    }
}

/// mFocusCameraOnShipGroup: the camera goes to the ship nearest the
/// middle of the group's living ships.
pub fn focusGroup(m: *MapState, k: u8) void {
    var sum: [3]f32 = .{ 0, 0, 0 };
    var n: f32 = 0;
    for (m.groups[0][k].items) |id| {
        const e = m.world.get(id) orelse continue;
        if (!e.alive) continue;
        for (0..3) |c| sum[c] += e.position[c];
        n += 1;
    }
    if (n == 0) return;
    const mid: [3]f32 = .{ sum[0] / n, sum[1] / n, sum[2] / n };
    var best: ?[3]f32 = null;
    var best_d: f32 = std.math.inf(f32);
    for (m.groups[0][k].items) |id| {
        const e = m.world.get(id) orelse continue;
        if (!e.alive) continue;
        var d: f32 = 0;
        for (0..3) |c| d += (e.position[c] - mid[c]) * (e.position[c] - mid[c]);
        if (d < best_d) {
            best_d = d;
            best = e.position;
        }
    }
    if (best) |p| state.camera.target = toRender(p);
}

/// Ctrl+Minus (group_deselect): the selection leaves its groups.
pub fn clearFromGroups() void {
    const m = &(state.map orelse return);
    for (m.selection.items) |i| {
        const e = &m.world.entities.items[m.placed.items[i].entity];
        removeFromGroups(m, e.id);
        e.fleet = null;
        m.world.log.leftFleet(e.id);
    }
}

/// The "next craft" picks (cOverViewImp): `ship` is select_next_ship
/// (0x5201c0, any craft of the player's); the idle kinds are
/// SelectNextIdleShip (0x5205f0) with eIdleShipTypes 0 combat ([ the
/// "]" key), 1 non-combat (","), 3 construction (".") and 4 any (the
/// Idle button); `trade` is SelectNextTradeStation (0x520580: trading
/// stations and the recycling yard, "/").
pub const SelectKind = enum { ship, idle_any, idle_combat, idle_non_combat, idle_construction, trade };

/// Whether placed object `i` is a candidate for `kind`. Idle: not a
/// starbase, and no current command (GetCurrentCommand none: here no
/// move, attack, job, duty or mining). The original's craft list also
/// holds stations, which never have a command; only crafts that can move
/// count here (stations would always be "idle").
pub fn selectCandidate(m: *const MapState, i: usize, kind: SelectKind) bool {
    const p = &m.placed.items[i];
    const e = &m.world.entities.items[p.entity];
    if (!e.alive or e.team != 1 or !e.complete()) return false;
    const t = e.object_type orelse return false;
    switch (kind) {
        .trade => return t.kind == .trading_station or std.ascii.eqlIgnoreCase(t.odf, "brecycle"),
        .ship => return p.mobile,
        else => {},
    }
    if (!p.mobile or t.kind == .starbase) return false;
    if (e.goal != null or e.attack != null or e.job != null or e.duty != .none or e.miner != 0) return false;
    const combat = e.weapons().len > 0;
    return switch (kind) {
        .idle_any => true,
        .idle_combat => combat,
        .idle_non_combat => !combat,
        .idle_construction => !combat and t.build_items.len > 0,
        else => false,
    };
}

/// The next candidate after the one picked last (else the first; else
/// the last one again) becomes the selection; `center` moves the camera
/// to it (the Idle button does, the keys do not).
pub fn selectNext(m: *MapState, kind: SelectKind, center: bool) void {
    const last = &state.select_last[@backingInt(kind)];
    var first: ?usize = null;
    var next: ?usize = null;
    var again: ?usize = null;
    var past = last.* == 0;
    for (m.placed.items, 0..) |*p, i| {
        const e = &m.world.entities.items[p.entity];
        if (e.id == last.*) {
            past = true;
            if (selectCandidate(m, i, kind)) again = i;
            continue;
        }
        if (!selectCandidate(m, i, kind)) continue;
        if (first == null) first = i;
        if (past and next == null) next = i;
    }
    const i = next orelse first orelse again orelse return;
    const e = &m.world.entities.items[m.placed.items[i].entity];
    last.* = e.id;
    m.selection.clearRetainingCapacity();
    m.selection.append(state.gpa, i) catch {};
    if (center) state.camera.target = toRender(e.position);
}

/// A click on a portrait of a group selection (ShipIcon::Simulate
/// 0x4f7470, cOverViewImp::Select 0x51f600): only that ship is selected;
/// with Shift it leaves the selection instead.
pub fn portraitClick(m: *MapState, id: u32, shift: bool) void {
    const i = placedIndexOf(m, id) orelse return;
    // Select ends any order or placement waiting for a click.
    state.targeting = null;
    state.pending_order = null;
    state.placing = null;
    if (shift) {
        if (std.mem.indexOfScalar(usize, m.selection.items, i)) |k| _ = m.selection.orderedRemove(k);
        return;
    }
    m.selection.clearRetainingCapacity();
    m.selection.append(state.gpa, i) catch return;
    voice(m, i, .select);
}

/// focus_next_selected (cOverViewImp, "\\" key): the camera goes to the
/// next unit of the selection, round the list.
pub fn focusNextSelected(m: *MapState) void {
    if (m.selection.items.len == 0) return;
    state.focus_index = (state.focus_index + 1) % m.selection.items.len;
    const e = &m.world.entities.items[m.placed.items[m.selection.items[state.focus_index]].entity];
    state.camera.target = toRender(e.position);
}

pub fn selectTeam(team: i32) void {
    if (state.map == null) return;
    const m = &state.map.?;
    m.selection.clearRetainingCapacity();
    for (m.placed.items, 0..) |*p, i| {
        if (p.mobile and m.world.entities.items[p.entity].team == team) m.selection.append(state.gpa, i) catch {};
    }
}

/// Selects team-1 objects whose centre is inside the dragged rectangle
/// (any team if none of team 1 is).
/// Seconds between the clicks of a double click (the Windows default).
pub const double_click_time: f32 = 0.5;

/// cOverViewImp::Select (0x51f600) takes no more than 16.
pub const max_selection = 16;

/// cOverViewImp::mSelectOnscreen (0x51f970): every living object of the
/// clicked one's class whose centre is on screen, the player's own,
/// up to a full selection; added to the selection with Shift.
pub fn selectOnscreen(m: *MapState, clicked: usize, add: bool) void {
    const ce = &m.world.entities.items[m.placed.items[clicked].entity];
    const ct = ce.object_type orelse return;
    if (ce.team != 1) {
        // Not the player's: just that one.
        if (!add) m.selection.clearRetainingCapacity();
        if (std.mem.indexOfScalar(usize, m.selection.items, clicked) == null) m.selection.append(state.gpa, clicked) catch {};
        return;
    }
    if (!add) m.selection.clearRetainingCapacity();
    const w = sapp.widthf();
    const h = sapp.heightf();
    const vp = viewProjection(w, h);
    // The clicked one first, then the rest.
    if (std.mem.indexOfScalar(usize, m.selection.items, clicked) == null) m.selection.append(state.gpa, clicked) catch {};
    for (m.placed.items, 0..) |*p, i| {
        if (m.selection.items.len >= max_selection) break;
        const e = &m.world.entities.items[p.entity];
        if (!e.alive or e.team != 1 or e.object_type != ct) continue;
        const s = project(vp, placedPosition(p), w, h) orelse continue;
        if (s.x < 0 or s.x > w or s.y < 0 or s.y > h) continue;
        if (std.mem.indexOfScalar(usize, m.selection.items, i) == null) m.selection.append(state.gpa, i) catch {};
    }
    voice(m, clicked, .select);
}

pub fn boxSelect(x0: f32, y0: f32, x1: f32, y1: f32, add: bool) void {
    const m = if (state.map) |*mm| mm else return;
    const w = sapp.widthf();
    const h = sapp.heightf();
    const vp = viewProjection(w, h);
    const lo_x = @min(x0, x1);
    const hi_x = @max(x0, x1);
    const lo_y = @min(y0, y1);
    const hi_y = @max(y0, y1);
    if (!add) m.selection.clearRetainingCapacity();
    for (0..2) |pass| {
        for (m.placed.items, 0..) |*p, i| {
            const e = &m.world.entities.items[p.entity];
            if (!e.alive or !p.mobile) continue;
            if (pass == 0 and e.team != 1) continue;
            const s = project(vp, placedPosition(p), w, h) orelse continue;
            if (s.x < lo_x or s.x > hi_x or s.y < lo_y or s.y > hi_y) continue;
            if (m.selection.items.len >= max_selection) break;
            if (std.mem.indexOfScalar(usize, m.selection.items, i) == null) m.selection.append(state.gpa, i) catch {};
        }
        if (m.selection.items.len > 0) break;
    }
}

/// Ids of the player's selected objects (team 1), up to 64.
pub fn ownSelected(m: *const MapState) []const u32 {
    const S = struct {
        var ids: [64]u32 = undefined;
    };
    var n: usize = 0;
    for (m.selection.items) |sel| {
        const e = &m.world.entities.items[m.placed.items[sel].entity];
        // Stations still being built take no orders.
        // A colonised planet is its colonists'.
        if (sim.World.ownerTeam(e) != 1 or !e.alive or !e.complete() or n == S.ids.len) continue;
        S.ids[n] = e.id;
        n += 1;
    }
    return S.ids[0..n];
}

/// The selection's formation: its first own ship's (each ship keeps its
/// own, CraftProcess::SetFormation).
pub fn selectionFormation(m: *const MapState) FormationChoice {
    for (m.selection.items) |sel| {
        const e = &m.world.entities.items[m.placed.items[sel].entity];
        if (e.team == 1 and m.placed.items[sel].mobile) return @fromBackingInt(@intCast(@min(e.formation, @backingInt(FormationChoice.wall))));
    }
    return .loose;
}

/// The formation shape picked for group moves, loading the game's files
/// on first use; null for a loose grid.
pub fn currentFormation(m: *const MapState, n: usize) ?sim.formation.Formation {
    const choice = selectionFormation(m);
    if (choice == .loose) return null;
    if (state.formations == null) {
        state.formations = .{ .arena = std.heap.ArenaAllocator.init(state.gpa), .column = null, .wall = null };
        const fs = &state.formations.?;
        const a = fs.arena.allocator();
        if (armada.files.openDir(state.io, state.install.dir, "AI")) |ai_dir_const| {
            var ai_dir = ai_dir_const;
            defer ai_dir.close(state.io);
            if (armada.files.openDir(state.io, ai_dir, "formations")) |dir_const| {
                var dir = dir_const;
                defer dir.close(state.io);
                if (dir.readFileAlloc(state.io, "Column.frm", a, .limited(1 << 20))) |src| {
                    fs.column = sim.formation.parse(a, "Column", src) catch null;
                } else |_| {}
                if (dir.readFileAlloc(state.io, "AssaultWall.frm", a, .limited(1 << 20))) |src| {
                    fs.wall = sim.formation.parse(a, "AssaultWall", src) catch null;
                } else |_| {}
            } else |_| {}
        } else |_| {}
    }
    const fs = &state.formations.?;
    const a = fs.arena.allocator();
    return switch (choice) {
        .loose => null,
        .column => fs.column,
        .wall => fs.wall,
        .sheet => sim.formation.builtin(a, .sheet, n) catch null,
        .cross => sim.formation.builtin(a, .cross, n) catch null,
        .x => sim.formation.builtin(a, .x, n) catch null,
    };
}

/// The player's movable selected ships (placed indices) into `out`.
pub fn ownMovers(m: *const MapState, out: *std.ArrayList(usize)) void {
    for (m.selection.items) |sel| if (m.placed.items[sel].mobile and m.world.entities.items[m.placed.items[sel].entity].team == 1) {
        out.append(state.gpa, sel) catch return;
    };
}
