//! The game HUD: buttons, build queues, the palette menus, cursors, bars.

const std = @import("std");
const Io = std.Io;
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
const FormationChoice = @import("state.zig").FormationChoice;
const HudButton = @import("state.zig").HudButton;
const MapState = @import("state.zig").MapState;
const Order = @import("state.zig").Order;
const PaletteMenu = @import("state.zig").PaletteMenu;
const announce = @import("sound.zig").announce;
const applyOverview = @import("camera.zig").applyOverview;
const buildItem = @import("build.zig").buildItem;
const activeTint = @import("tooltips.zig").activeTint;
const buttonTint = @import("tooltips.zig").buttonTint;
const cancelBuild = @import("build.zig").cancelBuild;
const commGiveResource = @import("panels.zig").commGiveResource;
const commGiveUnits = @import("panels.zig").commGiveUnits;
const comm_resources = @import("panels.zig").comm_resources;
const commandTipKeys = @import("tooltips.zig").commandTipKeys;
const disabledTint = @import("panels.zig").disabledTint;
const drawComm = @import("panels.zig").drawComm;
const drawInfoBar = @import("info.zig").drawInfoBar;
const drawInfoMulti = @import("info.zig").drawInfoMulti;
const drawInfoSingle = @import("info.zig").drawInfoSingle;
const drawMinimap = @import("minimap.zig").drawMinimap;
const drawObjectTooltip = @import("tooltips.zig").drawObjectTooltip;
const drawObjectives = @import("panels.zig").drawObjectives;
const drawPortraitPanel = @import("cutscene.zig").drawPortraitPanel;
const gameEvent = @import("sound.zig").gameEvent;
const groundPoint = @import("input.zig").groundPoint;
const hasCrew = @import("info.zig").hasCrew;
const hoverTime = @import("tooltips.zig").hoverTime;
const infoVariant = @import("info.zig").infoVariant;
const info_build_keys = @import("info.zig").info_build_keys;
const info_single_keys = @import("info.zig").info_single_keys;
const minimapCentre = @import("input.zig").minimapCentre;
const moveCursor = @import("input.zig").moveCursor;
const odfTipKeys = @import("tooltips.zig").odfTipKeys;
const orderAttackWith = @import("input.zig").orderAttackWith;
const mendPick = @import("input.zig").mendPick;
const orderMove = @import("input.zig").orderMove;
const ownMovers = @import("select.zig").ownMovers;
const ownSelected = @import("select.zig").ownSelected;
const pickShip = @import("input.zig").pickShip;
const placedPosition = @import("models.zig").placedPosition;
const placementSpot = @import("build.zig").placementSpot;
const popupAtMouse = @import("input.zig").popupAtMouse;
const project = @import("draw.zig").project;
const selectNext = @import("select.zig").selectNext;
const selectionFormation = @import("select.zig").selectionFormation;
const showTooltip = @import("tooltips.zig").showTooltip;
const techItemName = @import("tooltips.zig").techItemName;
const toRender = @import("frame.zig").toRender;
const tooltipDelay = @import("tooltips.zig").tooltipDelay;
const uiString = @import("tooltips.zig").uiString;
const useSpecial = @import("build.zig").useSpecial;
const specialLead = @import("build.zig").specialLead;
const voice = @import("sound.zig").voice;
const yardGroup = @import("build.zig").yardGroup;
const portraitClick = @import("select.zig").portraitClick;

/// (Re)loads the interface for `race` when it changes.
pub fn ensureHud(race: []const u8) void {
    if (state.hud != null and std.ascii.eqlIgnoreCase(state.hud_race, race)) return;
    if (state.hud) |*hd| hd.deinit();
    state.hud = render.hud.Hud.init(state.gpa, state.io, state.install.dir, &state.textures, race) catch |err| blk: {
        std.debug.print("mapview: no in-game interface for {s} ({t})\n", .{ race, err });
        break :blk null;
    };
    const n = @min(race.len, state.hud_race_buf.len);
    @memcpy(state.hud_race_buf[0..n], race[0..n]);
    state.hud_race = state.hud_race_buf[0..n];
    if (state.hud) |*hd| state.hud_ui.virtual = hd.screen;
}

pub fn addButton(b: HudButton) void {
    if (state.button_count < state.buttons.len) {
        state.buttons[state.button_count] = b;
        state.button_count += 1;
    }
}

/// The topmost interface region under a window point.
pub fn hudButtonAt(x: f32, y: f32) ?HudButton {
    var i = state.button_count;
    while (i > 0) {
        i -= 1;
        if (state.buttons[i].contains(x, y)) return state.buttons[i];
    }
    return null;
}

pub fn hudClick(b: HudButton) void {
    const m = if (state.map) |*mm| mm else return;
    switch (b.action) {
        .build => |n| buildItem(n),
        .portrait => |id| portraitClick(m, id, false),
        .special => |n| {
            const e = specialLead(m) orelse return;
            var sbuf: [sim.max_specials]sim.types.Special = undefined;
            const list = m.world.specialsOf(e, &sbuf);
            if (n >= list.len) return;
            if (list[n].need_target) {
                state.targeting = n;
                state.build_message = "click the target (right-click cancels)";
            } else useSpecial(n);
        },
        .minimap => minimapCentre(),
        .panel, .inert => {},
        .show_more => state.show_more = !state.show_more,
        // OpenMenu (0x4ff080): do_escape, the in-game Options menu.
        .menu => if (link.embedded) {
            link.menu_requested = true;
        },
        .toggle_view => {
            state.tactical = !state.tactical;
            // TacticalCamera starts at cfg_DEFAULT_TACTICAL_ZOOM (10) x 100.
            if (state.tactical) state.camera.distance = 1000 else applyOverview();
        },
        .idle => selectNext(m, .idle_any, true),
        .help => state.tooltip_mode = (state.tooltip_mode + 1) % 3,
        .palette_mode => state.palette_popup = !state.palette_popup,
        .comm => {
            state.show_comm = !state.show_comm;
            if (state.show_comm) state.show_objectives = false;
        },
        .comm_select => |t| state.comm_team = t,
        .comm_step => |st| {
            const r = comm_resources[@backingInt(st.kind)];
            const a = &state.comm_amounts[@backingInt(st.kind)];
            a.* = if (st.up) @min(a.* + r.step, r.max) else @max(a.* - r.step, r.min);
        },
        .comm_give => |k| commGiveResource(m, k),
        .comm_give_units => commGiveUnits(m),
        .ship_filter => state.minimap.ship_filter +%= 1,
        .station_filter => state.minimap.station_filter +%= 1,
        .objectives => state.show_objectives = !state.show_objectives,
        .order => |o| switch (o) {
            .move, .attack => {
                state.pending_order = o;
                state.build_message = if (o == .move) "click the destination (right-click cancels)" else "click the target (right-click cancels)";
            },
            .stop => for (m.selection.items) |i| m.world.stop(m.world.entities.items[m.placed.items[i].entity].id),
            .build_menu => state.palette_menu = .build,
            .orders_menu => state.palette_menu = .orders,
            .alert_menu => state.palette_menu = .alert,
            .back => state.palette_menu = .root,
            .alert_green, .alert_yellow, .alert_red => {
                const lv: sim.Alert = switch (o) {
                    .alert_green => .green,
                    .alert_yellow => .yellow,
                    else => .red,
                };
                for (ownSelected(m)) |id| m.world.setAlert(id, lv);
                // CraftProcess::Handle_New_Command (0x4303b6): the
                // captain's alert voice (Craft::Say), else the computer's.
                if (ownSelected(m).len > 0) if (m.world.getConst(ownSelected(m)[0])) |e| if (e.object_type) |t| {
                    const own = switch (lv) {
                        .red => t.event_red_alert,
                        .yellow => t.event_yellow_alert,
                        .green => t.event_green_alert,
                    };
                    const race = if (e.race().len > 0) e.race() else m.player_race;
                    if (own.len > 0) {
                        if (state.audio) |*a| a.playEvent(own, race, 0.9);
                    } else announce(switch (lv) {
                        .red => "ComputerRedAlert",
                        .yellow => "ComputerYellowAlert",
                        .green => "ComputerGreenAlert",
                    }, e.team, toRender(e.position), race);
                };
                state.palette_menu = .root;
            },
            .guard, .patrol, .transport, .rally => {
                // Pressed again while transporting: stop (StopTransport).
                if (o == .transport) {
                    var any = false;
                    for (ownSelected(m)) |id| if (m.world.getConst(id)) |e| {
                        if (e.duty == .transport) any = true;
                    };
                    if (any) {
                        for (ownSelected(m)) |id| m.world.stopTransport(id);
                        state.pending_order = null;
                        return;
                    }
                }
                state.pending_order = o;
                state.build_message = switch (o) {
                    .guard => "click what to guard (right-click cancels)",
                    .patrol => "click where to patrol to (right-click cancels)",
                    .transport => "click who to transport crew to (right-click cancels)",
                    else => "click the rally point (right-click cancels)",
                };
            },
            .scout => for (ownSelected(m)) |id| m.world.orderScout(id),
            .repair_dock => {
                for (ownSelected(m)) |id| m.world.orderRepair(id);
                // Handle_New_Command (0x431384): with nowhere to repair
                // (Shipyard::HasShipyard), the computer says CannotRepair.
                if (ownSelected(m).len > 0) if (m.world.getConst(ownSelected(m)[0])) |e| {
                    if (e.movement.canMove() and e.duty != .repair and !e.priority_repair) announce("CannotRepair", e.team, toRender(e.position), m.player_race);
                };
            },
            .priority_repair => for (ownSelected(m)) |id| m.world.orderPriorityRepair(id),
            .mend => {
                state.pending_order = o;
                state.build_message = "click the ship to repair (right-click cancels)";
            },
            .buy_dilithium, .buy_metal, .sell_dilithium, .sell_metal, .recycle_metal, .recycle_dilithium => if (m.selection.items.len == 1) {
                const id = m.world.entities.items[m.placed.items[m.selection.items[0]].entity].id;
                const r: sim.World.ExchangeResult = switch (o) {
                    .buy_dilithium => m.world.buyResource(id, .dilithium),
                    .buy_metal => m.world.buyResource(id, .metal),
                    .sell_dilithium => m.world.sellResource(id, .dilithium),
                    .sell_metal => m.world.sellResource(id, .metal),
                    .recycle_metal => m.world.recycleResource(id, .dilithium),
                    else => m.world.recycleResource(id, .metal),
                };
                // ComputerVoice topics 0x33..0x35.
                switch (r) {
                    .short_latinum => gameEvent("InsufficientLatinumToBuy", m.player_race),
                    .short_dilithium => gameEvent("InsufficientDilithiumToBuy", m.player_race),
                    .short_metal => gameEvent("InsufficientMetalToBuy", m.player_race),
                    .done, .refused => {},
                }
            },
            .start_trade, .end_trade => {
                state.pending_order = o;
                state.build_message = if (o == .start_trade) "click the trading station to load at (right-click cancels)" else "click the trading station to deliver to (right-click cancels)";
            },
            .harvest, .colonize, .capture => {
                state.pending_order = o;
                state.build_message = switch (o) {
                    .harvest => "click the moon to mine (right-click cancels)",
                    .colonize => "click the planet to colonise (right-click cancels)",
                    else => "click the ship to capture (right-click cancels)",
                };
            },
            .hunt => for (ownSelected(m)) |id| m.world.orderHunt(id),
            .decommission => {
                for (ownSelected(m)) |id| m.world.orderDecommission(id);
                // Handle_New_Command (0x431804): Ship- or StationDecommission.
                if (ownSelected(m).len > 0) if (m.world.getConst(ownSelected(m)[0])) |e| if (e.duty == .decommission) {
                    const station = if (e.object_type) |t| sim.types.isStation(t.kind) else false;
                    announce(if (station) "StationDecommission" else "ShipDecommission", e.team, toRender(e.position), m.player_race);
                };
            },
            .recrew => {
                // Lit while recrewing; pressing it then stops.
                var any_recrewing = false;
                for (ownSelected(m)) |id| if (m.world.getConst(id)) |e| {
                    if (e.recrewing) any_recrewing = true;
                };
                if (any_recrewing) {
                    for (ownSelected(m)) |id| m.world.stopRecrew(id);
                    return;
                }
                for (ownSelected(m)) |id| m.world.recrew(id);
                // Handle_New_Command (0x430267): StationRecrewing.
                if (ownSelected(m).len > 0) if (m.world.getConst(ownSelected(m)[0])) |e| if (e.recrewing) {
                    announce("StationRecrewing", e.team, toRender(e.position), m.player_race);
                };
            },
            .formations_menu => state.palette_menu = .formations,
            .ai_menu => state.palette_menu = .ai,
            .trade_menu => state.palette_menu = .trade,
            // The trade menu: what the selected cargo ships load next.
            .trade_dilithium, .trade_latinum, .trade_metal, .trade_crew, .trade_goods => {
                const cargo: sim.TradeCargo = switch (o) {
                    .trade_dilithium => .dilithium,
                    .trade_latinum => .latinum,
                    .trade_metal => .metal,
                    .trade_crew => .crew,
                    else => .goods,
                };
                for (ownSelected(m)) |id| m.world.setTradeCargo(id, cargo);
            },
            .move_low, .move_med, .move_high => for (ownSelected(m)) |id| m.world.setMoveAutonomy(id, switch (o) {
                .move_low => .low,
                .move_med => .medium,
                else => .high,
            }),
            .sw_none, .sw_med, .sw_high => for (ownSelected(m)) |id| m.world.setSpecialAutonomy(id, switch (o) {
                .sw_none => .none,
                .sw_med => .medium,
                else => .high,
            }),
            .atk_direct, .atk_circle, .atk_clover, .atk_flyby => for (ownSelected(m)) |id| m.world.setAttackMode(id, switch (o) {
                .atk_circle => .circle,
                .atk_clover => .cloverleaf,
                .atk_flyby => .flyby,
                else => .direct,
            }),
            .form_loose, .form_column, .form_sheet, .form_cross, .form_x, .form_wall => {
                // CraftProcess::SetFormation: on each selected ship.
                const choice: FormationChoice = switch (o) {
                    .form_column => .column,
                    .form_sheet => .sheet,
                    .form_cross => .cross,
                    .form_x => .x,
                    .form_wall => .wall,
                    else => .loose,
                };
                for (ownSelected(m)) |id| if (m.world.get(id)) |e| {
                    e.formation = @backingInt(choice);
                };
                state.palette_menu = .root;
            },
            .cancel_last => cancelBuild(),
            .unsupported => state.build_message = "not implemented yet",
        },
        .cancel => |n| if (m.selection.items.len == 1) {
            m.world.cancelBuildAt(m.world.entities.items[m.placed.items[m.selection.items[0]].entity].id, n);
        },
    }
}

/// Carries out a move or attack palette order at the mouse.
pub fn pendingOrder(m: *MapState, o: Order) void {
    state.build_message = "";
    switch (o) {
        .move => {
            var movers: std.ArrayList(usize) = .empty;
            defer movers.deinit(state.gpa);
            for (m.selection.items) |sel| if (m.placed.items[sel].mobile) movers.append(state.gpa, sel) catch return;
            orderMove(m, movers.items, state.alt);
            if (m.selection.items.len > 0) voice(m, m.selection.items[0], .move);
        },
        .attack => {
            const picked = pickShip(m) orelse return;
            const te = m.world.entities.items[m.placed.items[picked].entity];
            var attackers: std.ArrayList(usize) = .empty;
            defer attackers.deinit(state.gpa);
            for (m.selection.items) |sel| {
                if (sel == picked) continue;
                attackers.append(state.gpa, sel) catch {};
            }
            orderAttackWith(m, attackers.items, te.id);
            if (m.selection.items.len > 0) voice(m, m.selection.items[0], .attack);
        },
        .mend => {
            const picked = pickShip(m) orelse return;
            const te = m.world.entities.items[m.placed.items[picked].entity];
            const mp = mendPick(m) orelse return announce("InvalidAction", 1, null, m.player_race);
            if (!mp.can) return announce("InvalidAction", 1, null, m.player_race);
            for (ownSelected(m)) |id| if (id != te.id) m.world.orderMend(id, te.id);
            mp.speak(m);
        },
        .harvest => {
            const picked = pickShip(m) orelse return;
            const te = m.world.entities.items[m.placed.items[picked].entity];
            if (te.object_type == null or te.object_type.?.resource == null) return;
            for (ownSelected(m)) |id| if (m.world.get(id)) |e| if (e.object_type) |t| if (t.miner != null) m.world.orderMine(id, te.id);
        },
        .start_trade, .end_trade => {
            const picked = pickShip(m) orelse return;
            const te = m.world.entities.items[m.placed.items[picked].entity];
            for (ownSelected(m)) |id| {
                if (o == .start_trade) m.world.orderTradeStart(id, te.id) else m.world.orderTradeEnd(id, te.id);
            }
        },
        .capture => {
            const picked = pickShip(m) orelse return;
            const te = m.world.entities.items[m.placed.items[picked].entity];
            for (ownSelected(m)) |id| if (m.world.get(id)) |e| if (e.object_type) |t| if (t.assault) m.world.orderCapture(id, te.id);
            if (m.selection.items.len > 0) voice(m, m.selection.items[0], .attack);
        },
        .colonize => {
            const picked = pickShip(m) orelse return;
            const te = m.world.entities.items[m.placed.items[picked].entity];
            for (ownSelected(m)) |id| if (m.world.get(id)) |e| {
                if (sim.World.colonizeSpecial(e) != null and m.world.canColonize(e, &te)) m.world.orderColonize(id, te.id);
            };
        },
        .guard, .transport => {
            const picked = pickShip(m) orelse return;
            const te = m.world.entities.items[m.placed.items[picked].entity];
            // The disabled transport action (0x400d): UnableToTransport
            // (0x27, PopupPalette::BroadcastCommand) and no order.
            if (o == .transport) {
                var can = false;
                for (ownSelected(m)) |id| if (m.world.getConst(id)) |e| {
                    if (m.world.canBeamTo(e, &te)) can = true;
                };
                if (!can) {
                    announce("UnableToTransport", 1, null, m.player_race);
                    return;
                }
            }
            for (ownSelected(m)) |id| if (id != te.id) {
                if (o == .guard) m.world.orderGuard(id, te.id) else m.world.orderTransport(id, te.id);
            };
            if (m.selection.items.len > 0) voice(m, m.selection.items[0], .move);
        },
        .patrol, .rally => {
            const at = groundPoint(0) orelse return;
            const world_at: [3]f32 = .{ at[0], 0, -at[2] };
            for (ownSelected(m)) |id| {
                if (o == .patrol) m.world.orderPatrol(id, world_at) else m.world.setRally(id, world_at);
            }
            if (o == .patrol and m.selection.items.len > 0) voice(m, m.selection.items[0], .move);
        },
        else => {},
    }
}

/// The game's cursor for what a click would do here (cursor.spr), drawn
/// last with the system pointer hidden; the system pointer comes back
/// where the game's interface is not loaded.
pub fn drawCursor(w: f32, h: f32) void {
    const hd = if (state.hud) |*x| x else null;
    const want_hidden = hd != null and state.map != null;
    if (want_hidden != state.os_cursor_hidden) {
        sapp.showMouse(!want_hidden);
        state.os_cursor_hidden = want_hidden;
    }
    const hud = hd orelse return;
    const m = if (state.map) |*mm| mm else return;
    const u = &state.hud_ui;
    u.begin(w, h);
    // The pointer is in window coordinates: no panel anchoring, or it
    // would be drawn away from the real pointer over a moved panel.
    const saved = u.anchor_count;
    u.anchor_count = 0;
    defer u.anchor_count = saved;
    hud.time = state.time;
    if (!hud.drawCursor(u, cursorName(m), state.mouse[0], state.mouse[1], 36 * u.scale)) {
        _ = hud.drawCursor(u, "standard_cursor", state.mouse[0], state.mouse[1], 36 * u.scale);
    }
}

/// Which cursor: the interface's arrow over panels, the pending action's
/// cursor, else what a right-click on the object (or ground) under the
/// mouse would do with the player's selection.
pub fn cursorName(m: *MapState) []const u8 {
    if (hudButtonAt(state.mouse[0], state.mouse[1])) |b| {
        // Over the minimap with ships selected: where a right-click sends
        // them (warp; Alt: impulse).
        if (b.action == .minimap) {
            var movers: std.ArrayList(usize) = .empty;
            defer movers.deinit(state.gpa);
            ownMovers(m, &movers);
            if (movers.items.len > 0) return if (state.alt) "c_move" else "c_warp";
        }
        return "standard_cursor";
    }
    // ConstructionRig::GetAction (0x4afa30): c_nobuild where the station
    // cannot be placed.
    if (state.placing) |pl| {
        const site = groundPoint(0) orelse return "c_nobuild";
        return if (placementSpot(m, pl.item, toRender(site)).fits) "c_build" else "c_nobuild";
    }
    if (state.targeting != null) return "c_specweap";
    if (state.pending_order) |o| return switch (o) {
        .move => moveCursor(m, if (state.alt) "c_warp" else "c_move"),
        .attack => "c_attack",
        .guard => "c_guard",
        .patrol => "c_patrol",
        .rally => "c_rally",
        .mend => if (mendPick(m)) |mp| (if (mp.can) "c_repair" else "c_norepair") else "c_norepair",
        // GetAction for the transport mode: c_notransport when
        // CanStartTransportingTo fails for every selected transporter.
        .transport => blk: {
            const pi = pickShip(m) orelse break :blk "c_notransport";
            const te = &m.world.entities.items[m.placed.items[pi].entity];
            for (ownSelected(m)) |id| if (m.world.getConst(id)) |e| {
                if (m.world.canBeamTo(e, te)) break :blk "c_transport";
            };
            break :blk "c_notransport";
        },
        .start_trade, .end_trade => blk: {
            const yes: []const u8 = if (o == .start_trade) "c_strade" else "c_etrade";
            const no: []const u8 = if (o == .start_trade) "c_nostrade" else "c_noetrade";
            const pi = pickShip(m) orelse break :blk no;
            const tt = m.world.entities.items[m.placed.items[pi].entity].object_type orelse break :blk no;
            break :blk if (tt.kind == .trading_station) yes else no;
        },
        .harvest => if (pickShip(m)) |pi| (if (m.world.entities.items[m.placed.items[pi].entity].object_type) |t| (if (t.resource != null) "c_mining" else "c_nomining") else "c_nomining") else "c_nomining",
        .capture => blk: {
            const pi = pickShip(m) orelse break :blk "c_nocapture";
            const te = &m.world.entities.items[m.placed.items[pi].entity];
            const tt = te.object_type orelse break :blk "c_nocapture";
            break :blk if (sim.World.ownerTeam(te) != 1 and te.targetable() and sim.World.beamable(te) and tt.resource == null) "c_capture" else "c_nocapture";
        },
        .colonize => blk: {
            const pi = pickShip(m) orelse break :blk "c_nocolonize";
            const te = &m.world.entities.items[m.placed.items[pi].entity];
            for (m.selection.items) |i| {
                const e = &m.world.entities.items[m.placed.items[i].entity];
                if (e.team == 1 and sim.World.colonizeSpecial(e) != null and m.world.canColonize(e, te)) break :blk "c_colonize";
            }
            break :blk "c_nocolonize";
        },
        else => "c_arrow",
    };
    var own = false;
    var armed = false;
    var miner = false;
    var mobile = false;
    for (m.selection.items) |i| {
        const e = &m.world.entities.items[m.placed.items[i].entity];
        if (e.team != 1) continue;
        own = true;
        if (e.weapons().len > 0) armed = true;
        if (e.object_type) |t| if (t.miner != null) {
            miner = true;
        };
        if (m.placed.items[i].mobile) mobile = true;
    }
    // Alt: the warp cursor (blue) for ships that can move.
    if (state.alt and own and mobile) return moveCursor(m, "c_warp");
    if (pickShip(m)) |pi| {
        const te = &m.world.entities.items[m.placed.items[pi].entity];
        const tt = te.object_type;
        if (own and mobile and tt != null and tt.?.kind == .wormhole) return if (te.wormhole_partner != 0) "c_wormin" else "c_select";
        // Colony ships over a colonizable planet: c_colonize, or
        // c_nocolonize when none of them may (Colony::GetAction gives the
        // disabled colonise action, 0x4026).
        if (own and tt != null and tt.?.kind == .planet and tt.?.colonizable) {
            var any_colony = false;
            var can = false;
            for (m.selection.items) |i| {
                const e = &m.world.entities.items[m.placed.items[i].entity];
                if (e.team != 1 or sim.World.colonizeSpecial(e) == null) continue;
                any_colony = true;
                if (m.world.canColonize(e, te)) can = true;
            }
            if (any_colony) return if (can) "c_colonize" else "c_nocolonize";
        }
        if (mendPick(m)) |mp| return if (mp.can) "c_repair" else "c_norepair";
        if (own and miner and tt != null and tt.?.resource != null) return "c_mining";
        // The red target cursor: a ship of the selection may attack it
        // (a planet only when an enemy holds it and the ship has
        // `canAttackPlanets`).
        if (own and armed and te.targetable() and (tt == null or tt.?.resource == null)) {
            const is_planet = tt != null and tt.?.kind == .planet;
            const holder = sim.World.ownerTeam(te);
            const enemy = if (is_planet) holder >= 0 and holder != 1 and !m.world.alliedTeams(1, holder) else te.team != 1;
            if (enemy) for (m.selection.items) |i| {
                const e = &m.world.entities.items[m.placed.items[i].entity];
                if (e.team == 1 and e.weapons().len > 0 and sim.World.mayAttack(e, te)) return "c_attack";
            };
        }
        return "c_select";
    }
    if (own and mobile) return moveCursor(m, "c_move");
    return "c_arrow";
}

/// Window pixel position to sokol debugtext cell (16-pixel cells).
pub fn textAt(x: f32, y: f32) void {
    sdtx.pos(x / 16, y / 16);
}

pub fn drawGameHud(m: *MapState, view_proj: math.Mat4, w: f32, h: f32) void {
    state.button_count = 0;
    // GameObject::SetSelected: a craft frozen by a temporal displacement
    // (TimedPause) cannot be selected.
    {
        var k: usize = 0;
        while (k < m.selection.items.len) {
            if (m.world.entities.items[m.placed.items[m.selection.items[k]].entity].paused > 0) {
                _ = m.selection.orderedRemove(k);
            } else k += 1;
        }
    }
    const hd = if (state.hud) |*x| x else return;
    const u = &state.hud_ui;
    u.begin(w, h);
    // TimedScrambleInterface (nanites on one of the player's crafts):
    // the game jumbles the interface panels; opensa2 shakes the HUD.
    for (m.world.entities.items) |*se| if (se.alive and se.team == 1 and se.ui_scrambled > 0) {
        const k = state.time * 37;
        u.offset[0] += @sin(k) * 12 * u.scale;
        u.offset[1] += @cos(k * 1.3) * 9 * u.scale;
        break;
    };
    hd.time = state.time;
    const white = &hd.white;
    // Wide windows: the corner panels go to the window's corners (the
    // game's 4:3 layout puts them in the corners of a 4:3 screen); the
    // info panel and the command buttons stay in the middle.
    {
        var list: [4]render.ui.Ui.Anchor = undefined;
        var n: usize = 0;
        const sides = [_]struct { []const u8, @FieldType(render.ui.Ui.Anchor, "side") }{
            .{ "resourcePanelArea", .left }, .{ "minimapPanelArea", .left },
            .{ "buttonPanelArea", .right },  .{ "cinematicPanelArea", .right },
        };
        for (sides) |sd| if (hd.rect(sd[0])) |r_in| {
            var r = r_in;
            // The second button row pops out 50 below the button panel
            // (ButtonPanel::PostLoad's second rectangle); it goes to the
            // right with the panel.
            if (std.mem.eql(u8, sd[0], "buttonPanelArea") and state.show_more) r.h += 50;
            list[n] = .{ .rect = r, .side = sd[1] };
            n += 1;
        };
        u.setAnchors(list[0..n]);
    }

    // Selected objects get no health or shield bars over them in the
    // game; only their control group's number.
    for (m.selection.items) |i| {
        const p = &m.placed.items[i];
        const e = &m.world.entities.items[p.entity];
        const t = e.object_type orelse continue;
        if (t.max_health <= 0) continue;
        const s = project(view_proj, placedPosition(p), w, h) orelse continue;
        const bw: f32 = 48;
        const y = s.y - 30;
        // Its control group's number (SelectionDisplay::mDrawGroups),
        // in (0.8, 0.7, 0.2) on a dark square, above the object.
        if (e.fleet) |g| {
            var nb: [2]u8 = undefined;
            const digit = std.fmt.bufPrint(&nb, "{d}", .{g}) catch "";
            const at = u.toVirtual(s.x + bw / 2 + 4, y - 3);
            u.fillWindow(white, s.x + bw / 2 + 2, y - 4, 12, 14, .{ 0, 0, 0.3, 0.8 });
            hd.text(u, 12, at[0] + 1, at[1], .{ 0.8, 0.7, 0.2, 1 }, digit);
        }
    }

    // Selection box being dragged.
    if (state.press) |p| if (p.moved and p.button == .LEFT) {
        const x0 = @min(p.x, state.mouse[0]);
        const y0 = @min(p.y, state.mouse[1]);
        const bw = @abs(state.mouse[0] - p.x);
        const bh = @abs(state.mouse[1] - p.y);
        const c: [4]f32 = .{ 0.3, 1, 0.4, 0.9 };
        u.fillWindow(white, x0, y0, bw, 1, c);
        u.fillWindow(white, x0, y0 + bh, bw, 1, c);
        u.fillWindow(white, x0, y0, 1, bh, c);
        u.fillWindow(white, x0 + bw, y0, 1, bh, c);
    };

    // Panels.
    hd.drawPanel(u, "resourcePanelArea", "resourcePanel");
    hd.drawPanel(u, "minimapPanelArea", "minimapBackgroundPanel");
    hd.drawPanel(u, "buttonPanelArea", "buttonBackgroundPanel");
    drawPortraitPanel(hd, u);
    const yard = shipyardSelected(m);
    const info = infoVariant(m.selection.items.len, yard != null);
    // Wide windows: the corner panels moved out by the side margin, so the
    // info panel's frame stretches by as much on each side to meet them
    // (its contents keep their places).
    const info_extra = if (u.anchor_count > 0) u.offset[0] / u.scale else 0;
    // Its stretched ends reach under the corner panels' rectangles: drawn
    // without anchoring (the middle is not moved anyway).
    const anchors_saved = u.anchor_count;
    u.anchor_count = 0;
    // The panel's inside is darkened (infoBlackArea_N) under its frame.
    if (hd.rect(info.area)) |pa| {
        var kb: [24]u8 = undefined;
        const key = std.fmt.bufPrint(&kb, "infoBlackArea_{c}", .{info.area[info.area.len - 1]}) catch "infoBlackArea_1";
        if (hd.rect(key)) |ba| {
            const p0 = u.toWindow(pa.x + ba.x - info_extra, pa.y + ba.y);
            u.fillWindow(white, p0[0], p0[1], (ba.w + 2 * info_extra) * u.scale, ba.h * u.scale, .{ 0, 0, 0, 0.6 });
        }
    }
    hd.drawPanelWide(u, info.area, info.pieces, info_extra);
    u.anchor_count = anchors_saved;
    // ...and what is in it (the info bar, the unit's details, the group's
    // icons) spreads across the stretched frame with it, so it meets the
    // corner panels on both sides instead of keeping to the 4:3 middle.
    const info_spread: ?render.ui.Ui.Spread = if (info_extra > 0) blk: {
        const pa = hd.rect(info.area) orelse break :blk null;
        var kb: [24]u8 = undefined;
        const key = std.fmt.bufPrint(&kb, "infoBlackArea_{c}", .{info.area[info.area.len - 1]}) catch break :blk null;
        const ba = hd.rect(key) orelse render.ui.Rect{ .x = 0, .y = 0, .w = pa.w, .h = pa.h };
        if (ba.w <= 0) break :blk null;
        break :blk .{ .rect = pa, .centre = pa.x + ba.x + ba.w / 2, .k = (ba.w + 2 * info_extra) / ba.w };
    } else null;
    u.spread = info_spread;
    drawInfoBar(m, hd, u, info.area);
    u.spread = null;
    inline for (.{ "resourcePanelArea", "minimapPanelArea", "buttonPanelArea" }) |k| if (hd.rect(k)) |r| {
        const p0 = u.toWindow(r.x, r.y);
        // The button panel reaches 50 lower with its second row out
        // (ButtonPanel::PostLoad's second rectangle).
        const more: f32 = if (comptime std.mem.eql(u8, k, "buttonPanelArea")) (if (state.show_more) 50 else 0) else 0;
        addButton(.{ .x = p0[0], .y = p0[1], .w = r.w * u.scale, .h = (r.h + more) * u.scale, .action = .panel });
    };
    if (m.selection.items.len > 0) if (hd.rect(info.area)) |r| {
        const p0: [2]f32 = .{ u.offset[0] + (r.x - info_extra) * u.scale, u.offset[1] + r.y * u.scale };
        addButton(.{ .x = p0[0], .y = p0[1], .w = (r.w + 2 * info_extra) * u.scale, .h = r.h * u.scale, .action = .panel });
    };

    drawButtonPanel(hd, u);
    drawPalette(m, hd, u);
    drawObjectTooltip(m, hd, u);
    if (state.show_objectives) drawObjectives(m, w, h);
    if (state.show_comm) drawComm(m, hd, u);

    // ResourcePanel::PostLoad (0x4ff450): a ResourceComponent for each
    // resource (Crew, Officers, Dilithium, Latinum, Metal, Biomatter) at
    // `resource_<n>`, unless the race's interface configuration says
    // `no<Name> = 1` (Species 8472 shows only biomatter and officers).
    // Colours from InitResourceComponents (0x50a220); officers read
    // "in use/limit" (ResourceComponent::Render 0x50a030).
    const res = m.world.teams[1];
    if (hd.rect("resourcePanelArea")) |panel| {
        const names = [_][]const u8{ "Crew", "Officers", "Dilithium", "Latinum", "Metal", "Biomatter" };
        const values = [_]f32{ res.crew, res.officers, res.dilithium, res.latinum, res.metal, res.biomatter };
        const colours = [_][4]f32{ .{ 0, 1, 0, 1 }, .{ 1, 1, 1, 1 }, .{ 0.6, 0.9, 1, 1 }, .{ 1, 1, 0, 1 }, .{ 0.8, 0.8, 0.8, 1 }, .{ 1, 0, 0, 1 } };
        for (names, values, colours, 0..) |name, value, colour, k| {
            var kb: [24]u8 = undefined;
            const off = std.fmt.bufPrint(&kb, "no{s}", .{name}) catch continue;
            if ((hd.number(off) orelse 0) != 0) continue;
            const key = std.fmt.bufPrint(&kb, "resource_{d}", .{k}) catch continue;
            const r = hd.rect(key) orelse continue;
            var buf: [24]u8 = undefined;
            const txt = (if (k == 1)
                std.fmt.bufPrint(&buf, "{d:.0}/{d:.0}", .{ m.world.officers_used[1], m.world.officer_limit[1] })
            else
                std.fmt.bufPrint(&buf, "{d:.0}", .{@floor(value)})) catch continue;
            hd.textCentered(u, 24, .{ .x = panel.x + r.x, .y = panel.y + r.y, .w = r.w, .h = r.h }, colour, txt);
        }
    }

    drawMinimap(m, hd, u);

    // Info panel: the selected object, its build list and specials.
    if (m.selection.items.len == 0) return;
    u.spread = info_spread;
    defer u.spread = null;
    const panel = hd.rect(info.area) orelse return;
    const black = hd.rect("infoBlackArea_2") orelse Rect0;
    const origin = u.toWindow(panel.x + black.x + 10, panel.y + black.y + 8);
    var x = origin[0];
    var y = origin[1];
    const line = 18 * @max(u.scale * 1.6, 1);
    if (m.selection.items.len > 1) {
        drawInfoMulti(hd, u, m, panel);
        return;
    }
    const e = &m.world.entities.items[m.placed.items[m.selection.items[0]].entity];
    const t = e.object_type orelse return;
    const ti: usize = @intCast(std.math.clamp(e.team, 0, sim.economy.max_teams - 1));
    drawInfoSingle(hd, u, e, t, panel, m.team_rgb[ti], if (yard != null) info_build_keys else info_single_keys);
    if (yard != null) drawBuildQueue(hd, u, e, panel);
    // Construction and build queue (until the queue strip is drawn).
    const below = u.toWindow(panel.x + 386, panel.y + 158);
    x = below[0];
    y = below[1];
    _ = &line;
    // Our text for refused orders (the game has none): debug builds.
    if (build_options.debug and state.build_message.len > 0) {
        textAt(x, y);
        sdtx.color3f(1, 0.6, 0.4);
        sdtx.print("{s}", .{state.build_message});
        y += line;
    }
    _ = &x;
    _ = &y;
}

/// The button panel's eight buttons at `<name>ButtonArea`, with the
/// sprites `<name>_button` (gui_global.spr; the idle button is the
/// race's) and the GUI_BP_* tooltips (ButtonPanel::PostLoad 0x4fe670).
/// The second row (palette, help, menu) shows only while the more
/// button has it out (ButtonPanel::Render 0x4fefe0); there is no
/// background behind it.
pub fn drawButtonPanel(hd: *render.hud.Hud, u: *const render.ui.Ui) void {
    const bp = hd.rect("buttonPanelArea") orelse return;
    const Entry = struct { area: []const u8, sprite: []const u8, tip: []const u8, text: []const u8, action: @FieldType(HudButton, "action"), vtip: []const u8 };
    const buttons = [_]Entry{
        .{ .area = "idleButtonArea", .sprite = "idle_button", .tip = "GUI_BP_IDLE_TOOLTIP", .text = "Idle units", .action = .idle, .vtip = "GUI_BP_IDLE_VTOOLTIP" },
        .{ .area = "toggleButtonArea", .sprite = "toggle_button", .tip = "GUI_BP_TOGGLE_TOOLTIP", .text = "Toggle", .action = .toggle_view, .vtip = "GUI_BP_TOGGLE_VTOOLTIP" },
        .{ .area = "commButtonArea", .sprite = "comm_button", .tip = "GUI_BP_COMM_MENU", .text = "Communications", .action = .comm, .vtip = "GUI_CV_COMM_TOOLTIP" },
        .{ .area = "objectivesButtonArea", .sprite = "objectives_button", .tip = "GUI_BP_OBJECTIVES_TOOLTIP", .text = "Objectives", .action = .objectives, .vtip = "GUI_BP_OBJECTIVES_VTOOLTIP" },
        .{ .area = "moreButtonArea", .sprite = "more_button", .tip = "GUI_BP_MORE_TOOLTIP", .text = "More", .action = .show_more, .vtip = "GUI_BP_MORE_VTOOLTIP" },
        .{ .area = "paletteButtonArea", .sprite = "palette_button", .tip = "GUI_BP_PALETTE_TOOLTIP", .text = "Palette", .action = .palette_mode, .vtip = "GUI_BP_PALETTE_VTOOLTIP" },
        .{ .area = "helpButtonArea", .sprite = "help_button", .tip = "GUI_BP_HELP_TOOLTIP", .text = "Help", .action = .help, .vtip = "GUI_BP_HELP_VTOOLTIP" },
        .{ .area = "menuButtonArea", .sprite = "menu_button", .tip = "GUI_BP_MAIN_MENU", .text = "Menu", .action = .menu, .vtip = "GUI_CV_MAIN_TOOLTIP" },
    };
    for (buttons, 0..) |b, i| if (hd.rect(b.area)) |r| {
        if (i >= 5 and !state.show_more) continue;
        const a: render.ui.Rect = .{ .x = bp.x + r.x, .y = bp.y + r.y, .w = r.w, .h = r.h };
        const p0 = u.toWindow(a.x, a.y);
        // PostLoad's last step: a single player game (a campaign mission,
        // Transport::IsSinglePlayer) cannot use comm; any other
        // (instant action) has no objectives.
        const enabled = switch (b.action) {
            .comm => state.skirmish != null,
            .objectives => state.skirmish == null,
            else => true,
        };
        const button: HudButton = .{ .x = p0[0], .y = p0[1], .w = a.w * u.scale, .h = a.h * u.scale, .action = if (enabled) b.action else .panel };
        const hot = button.contains(state.mouse[0], state.mouse[1]);
        _ = hd.drawSprite(u, b.sprite, a, if (enabled) buttonTint(hot) else disabledTint());
        addButton(button);
        const vt = uiString(b.vtip, "");
        showTooltip(hd, u, hoverTime(60 + @as(u32, @intCast(i)), hot), &.{uiString(b.tip, b.text)}, if (vt.len > 0) &.{vt} else &.{});
    };
}

/// The single selected object if it builds without moving (a shipyard or
/// starbase): its panel shows the build queue.
pub fn shipyardSelected(m: *const MapState) ?*const sim.Entity {
    if (m.selection.items.len != 1) return null;
    const p = &m.placed.items[m.selection.items[0]];
    const e = &m.world.entities.items[p.entity];
    const t = e.object_type orelse return null;
    // Planets list build items (colonies) but show the planet display.
    if ((p.mobile and !sim.World.buildsInPlace(t)) or t.build_items.len == 0 or !e.complete() or t.kind == .planet) return null;
    return e;
}

/// Build button sprite for ODF `odf`: "b_<odf>", lower case.
pub fn buttonSprite(buf: []u8, odf_name: []const u8) []const u8 {
    const stem = if (std.mem.lastIndexOfScalar(u8, odf_name, '.')) |d| odf_name[0..d] else odf_name;
    const s = std.fmt.bufPrint(buf, "b_{s}", .{stem}) catch return "";
    return std.ascii.lowerString(s, s);
}

/// A shipyard's queue (infoBuildQueue_N) with the current item's progress
/// (infoProgressBar). Clicking an entry cancels it.
pub fn drawBuildQueue(hd: *render.hud.Hud, u_in: *const render.ui.Ui, e: *const sim.Entity, panel: render.ui.Rect) void {
    // The icons touch: in a widened panel the strip (and the progress bar
    // under it) moves as one piece with its middle instead of each icon
    // spreading out on its own.
    var lo: f32 = std.math.inf(f32);
    var hi: f32 = -std.math.inf(f32);
    var mid_y: f32 = 0;
    for (0..e.queue.len) |i| {
        var kb: [32]u8 = undefined;
        const r = hd.rect(std.fmt.bufPrint(&kb, "infoBuildQueue_{d}", .{i}) catch continue) orelse continue;
        const d = offset(panel, r);
        lo = @min(lo, d.x);
        hi = @max(hi, d.x + d.w);
        mid_y = d.y + d.h / 2;
    }
    const pin = if (hi > lo) u_in.pinned((lo + hi) / 2, mid_y) else u_in.*;
    const u = &pin;
    for (e.queue, 0..) |q, i| {
        const qt = q orelse break;
        var kb: [32]u8 = undefined;
        const r = hd.rect(std.fmt.bufPrint(&kb, "infoBuildQueue_{d}", .{i}) catch continue) orelse continue;
        const dst = offset(panel, r);
        var sb: [48]u8 = undefined;
        if (!hd.drawSprite(u, buttonSprite(&sb, qt.odf), dst, .{ 1, 1, 1, 1 })) {
            hd.text(u, 13, dst.x + 4, dst.y + 4, .{ 1, 1, 1, 1 }, if (qt.unit_name.len > 0) qt.unit_name else qt.odf);
        }
        const p0 = u.toWindow(dst.x, dst.y);
        addButton(.{ .x = p0[0], .y = p0[1], .w = dst.w * u.scale, .h = dst.h * u.scale, .action = .{ .cancel = i } });
    }
    // The bar is there (empty) when nothing is being built, as in the game.
    if (hd.rect("infoProgressBar")) |r| {
        const frac = if (e.queue[0]) |q| e.build_progress / @max(q.build_time, 0.1) else 0;
        // Under the strip, moved with it.
        constructionBar(hd, u, offset(panel, r), frac);
    }
}

/// The default font's size on the HUD (as the resource counters).
const exchange_text_size: f32 = 22;

pub const PaletteItem = struct {
    sprite_buf: [48]u8 = undefined,
    sprite_len: usize = 0,
    label: []const u8,
    action: @FieldType(HudButton, "action"),
    dim: bool = false,
    /// 0..1 of the button covered while a special recharges.
    cooldown: f32 = 0,
    cost: ?sim.economy.Resources = null,
    /// The current setting (framed): alert, autonomy, formation.
    selected: bool = false,
    /// The exchange rate drawn on the button (ControlButton::Render
    /// 0x4e64e0): latinum for 100 on the trading station's buy and sell
    /// buttons, the other resource for 100 on the recycler's.
    number: ?i32 = null,
    /// Its Input.map action: the command's name (allcommands.odf
    /// commandHotkeys), "bc_<odf>" to build, "wc_<weapon>" for a special.
    hotkey_buf: [48]u8 = undefined,
    hotkey_len: usize = 0,

    pub fn sprite(self: *const PaletteItem) []const u8 {
        return self.sprite_buf[0..self.sprite_len];
    }

    pub fn hotkey(self: *const PaletteItem) []const u8 {
        return self.hotkey_buf[0..self.hotkey_len];
    }

    /// `prefix` and the ODF name without its extension, lower case.
    pub fn setHotkey(self: *PaletteItem, prefix: []const u8, odf_name: []const u8) void {
        const stem = if (std.mem.lastIndexOfScalar(u8, odf_name, '.')) |d| odf_name[0..d] else odf_name;
        const t = std.fmt.bufPrint(&self.hotkey_buf, "{s}{s}", .{ prefix, stem }) catch return;
        self.hotkey_len = std.ascii.lowerString(t, t).len;
    }
};

/// The Input.map action of a palette order (the command ODFs' names in
/// allcommands.odf commandHotkeys, and the menu toggles).
pub fn orderHotkey(o: Order) []const u8 {
    return switch (o) {
        .attack => "attack",
        .stop => "stop",
        .guard => "guard",
        .patrol => "patrol",
        .scout => "scout",
        .hunt => "searchAndDestroy",
        .decommission => "decomm",
        .transport => "transport",
        .recrew => "recrew",
        .rally => "rally",
        .repair_dock => "repair",
        .priority_repair => "priorityRepair",
        .buy_dilithium => "buy_dilithium",
        .buy_metal => "buy_metal",
        .sell_dilithium => "sell_dilithium",
        .sell_metal => "sell_metal",
        .recycle_metal => "recycle_metal",
        .recycle_dilithium => "recycle_dilithium",
        .start_trade => "start_trade",
        .end_trade => "end_trade",
        .build_menu => "toggle_build",
        .orders_menu => "toggle_orders",
        .formations_menu => "toggle_formations",
        .ai_menu => "toggle_AI",
        .trade_menu => "toggle_trade",
        .back => "menu_back",
        .alert_green => "green",
        .alert_yellow => "yellow",
        .alert_red => "red",
        .move_low => "move_low",
        .move_med => "move_med",
        .move_high => "move_high",
        .sw_none => "special_weapon_autonomy_none",
        .sw_med => "special_weapon_autonomy_med",
        .sw_high => "special_weapon_autonomy_high",
        .trade_dilithium => "load_dilithium",
        .trade_latinum => "load_latinum",
        .trade_metal => "load_metal",
        .trade_crew => "load_crew",
        .cancel_last => "cancel",
        .harvest => "harvest",
        .colonize => "colonize",
        .capture => "capture",
        else => "",
    };
}

pub fn paletteItem(sprite: []const u8, label: []const u8, action: @FieldType(HudButton, "action")) PaletteItem {
    var it: PaletteItem = .{ .label = label, .action = action };
    if (action == .order) {
        const h = orderHotkey(action.order);
        @memcpy(it.hotkey_buf[0..h.len], h);
        it.hotkey_len = h.len;
    }
    const n = @min(sprite.len, it.sprite_buf.len);
    @memcpy(it.sprite_buf[0..n], sprite[0..n]);
    it.sprite_len = n;
    return it;
}

/// The palette's buttons on page `menu` for the selection (none when
/// that page does not apply to it).
pub fn paletteItems(m: *MapState, menu: PaletteMenu, items: *[30]PaletteItem) usize {
    if (m.selection.items.len == 0) return 0;
    const first = &m.world.entities.items[m.placed.items[m.selection.items[0]].entity];
    // A colonised planet is its colonists'.
    if (sim.World.ownerTeam(first) != 1 or ownSelected(m).len == 0) return 0;
    var n: usize = 0;
    const add = struct {
        pub fn f(list: []PaletteItem, count: *usize, it: PaletteItem) void {
            if (count.* < list.len) {
                list[count.*] = it;
                count.* += 1;
            }
        }
    }.f;

    // What the selection can do (the commands' "source" requirements).
    var any_ship = false;
    var any_armed = false;
    var any_crew = false;
    var any_cargo = false;
    var any_mender = false;
    var any_decom = false;
    var any_miner = false;
    var any_colony = false;
    var any_assault = false;
    var all_planets = true;
    for (m.selection.items) |i| {
        const e = &m.world.entities.items[m.placed.items[i].entity];
        if (sim.World.ownerTeam(e) != 1 or !e.complete()) continue;
        const planet = if (e.object_type) |t| t.kind == .planet else false;
        if (!planet) all_planets = false;
        // decom.odf: sourceNot = "planet".
        if (e.can_decommission and !planet) any_decom = true;
        if (e.object_type) |t| {
            if (t.repair_rate > 0) any_mender = true;
            if (t.miner != null) any_miner = true;
            if (t.assault) any_assault = true;
        }
        if (sim.World.colonizeSpecial(e) != null) any_colony = true;
        if (m.placed.items[i].mobile) any_ship = true;
        if (e.weapons().len > 0) any_armed = true;
        if (e.object_type) |t| if (hasCrew(t)) {
            any_crew = true;
        };
        if (e.team == 1) if (e.object_type) |t| if (t.cargo_ship) {
            any_cargo = true;
        };
    }
    const single: ?*sim.Entity = if (m.selection.items.len == 1) first else null;
    const st: ?*const sim.types.ObjectType = if (single) |e| e.object_type else null;
    // The producer the build menu and the rally point stand for: the
    // selected one, or (an opensa2 addition) the first of several of the
    // same type.
    const prod: ?*sim.Entity = single orelse yardGroup(m);
    const pt: ?*const sim.types.ObjectType = if (prod) |e| e.object_type else null;
    // A finished trading station of the player's: buy and sell (trade
    // menu); the recycler: recycle metal or dilithium (root).
    const trade_station = single != null and st != null and st.?.kind == .trading_station and single.?.complete();
    const recycler = single != null and st != null and st.?.recycler and single.?.complete();
    if (menu == .trade and !any_cargo and !trade_station) return 0;
    const facility = prod != null and (!m.placed.items[m.selection.items[0]].mobile or
        if (prod.?.object_type) |st0| sim.World.buildsInPlace(st0) else false);
    // A planet builds (its shield) only once the player has colonised it.
    const builder = prod != null and pt != null and pt.?.build_items.len > 0 and prod.?.complete() and
        (pt.?.kind != .planet or prod.?.colonized_by == 1);
    if (menu == .build and !builder) return 0;

    // Settings of the first selected own ship, shown as the current ones.
    const lead: ?*const sim.Entity = blk: {
        for (m.selection.items) |sel| {
            const e = &m.world.entities.items[m.placed.items[sel].entity];
            if (e.team == 1 and e.alive and e.complete()) break :blk e;
        }
        break :blk null;
    };
    const mark = struct {
        pub fn f(it: PaletteItem, on: bool) PaletteItem {
            var x = it;
            x.selected = on;
            return x;
        }
    }.f;
    switch (menu) {
        // The root row: stop (ships), recrew (facilities with crew),
        // orders, transport, build, formations (ships), rally point
        // (builder facilities), AI; then specials. The game's command
        // ODFs (odf/commands) put stop on the root menu (no `menu` key)
        // and the alert levels in the "ai" menu (alert.odf).
        .root => {
            if (any_ship) add(items, &n, paletteItem("b_stop", "Stop", .{ .order = .stop }));
            if (facility and single != null and st != null and hasCrew(st.?)) {
                var it = paletteItem("b_recrew", "Recrew", .{ .order = .recrew });
                // Lit while it recrews (pressing it again stops).
                it.selected = single.?.recrewing;
                it.dim = !it.selected and (single.?.crew >= sim.World.maxCrew(single.?) or m.world.teams[1].crew < 1);
                add(items, &n, it);
            }
            // PopupPaletteImp::mUpdateButtonsAndPosition (0x4fc670): no
            // orders menu for planets, nor (planet.odf: alert = 0) AI.
            if (!all_planets) add(items, &n, paletteItem("b_order", "Orders", .{ .order = .orders_menu }));
            if (any_crew) {
                // Craft::GetIsActive (0x4c70d1): lit while transporting.
                var it = paletteItem("b_transport", "Transport", .{ .order = .transport });
                for (ownSelected(m)) |id| if (m.world.getConst(id)) |e| {
                    if (e.duty == .transport) it.selected = true;
                };
                add(items, &n, it);
            }
            // The targeted root commands (no `menu` key, or "normal").
            if (any_miner) add(items, &n, paletteItem("b_harvest", "Harvest", .{ .order = .harvest }));
            if (any_colony) add(items, &n, paletteItem("b_colonize", "Colonize", .{ .order = .colonize }));
            if (any_assault) add(items, &n, paletteItem("b_capture", "Capture", .{ .order = .capture }));
            if (any_cargo or trade_station) add(items, &n, paletteItem("b_trade", "Trade", .{ .order = .trade_menu }));
            if (recycler) {
                // 100 / the recycler's recycleExchangeRate: what 100 of
                // the other resource costs.
                const rate = st.?.recycle_exchange_rate;
                const num: ?i32 = if (rate > 0) sim.World.recycleButtonNumber(rate) else null;
                var rm = paletteItem("b_recyclemet", "Recycle metal", .{ .order = .recycle_metal });
                rm.number = num;
                add(items, &n, rm);
                var rd = paletteItem("b_recycledil", "Recycle dilithium", .{ .order = .recycle_dilithium });
                rd.number = num;
                add(items, &n, rd);
            }
            if (builder) add(items, &n, paletteItem("b_build", "Build", .{ .order = .build_menu }));
            if (any_ship) add(items, &n, paletteItem("b_form", "Formations", .{ .order = .formations_menu }));
            // rally.odf wants `builder_ship`, which planets lack.
            if (builder and facility and !all_planets) add(items, &n, paletteItem("b_rally", "Rally point", .{ .order = .rally }));
            if (!all_planets) add(items, &n, paletteItem("b_aiMenu", "AI", .{ .order = .ai_menu }));
            var sbuf: [sim.max_specials]sim.types.Special = undefined;
            // The single selected object's, or those every ship of a
            // same-type selection shares (an opensa2 addition).
            if (specialLead(m)) |e| if (e.complete()) for (m.world.specialsOf(e, &sbuf), 0..) |sp, i| {
                // The colony pod is the colony ship's weapon1, not a
                // special weapon: the Colonize command stands for it.
                if (sp.kind == .colonize) continue;
                // Always-on specials (cloak detection) have no button.
                if (sim.types.isPassive(sp.kind)) continue;
                var sb: [48]u8 = undefined;
                var it = paletteItem(buttonSprite(&sb, sp.odf), if (sp.name.len > 0) sp.name else sp.odf, .{ .special = i });
                it.setHotkey("wc_", sp.odf);
                // Dim when no ship could use it; the cooldown shown is the
                // readiest ship's.
                var ready = false;
                var wait: f32 = std.math.floatMax(f32);
                for (m.selection.items) |sel| {
                    const g = &m.world.entities.items[m.placed.items[sel].entity];
                    if (m.selection.items.len > 1 and g.object_type != e.object_type) continue;
                    if (g.special_energy >= sp.cost and m.world.specialAvailable(g, sp)) ready = true;
                    wait = @min(wait, g.special_cooldowns[i]);
                }
                it.dim = sp.kind == .unsupported or !ready;
                if (wait > 0 and wait < std.math.floatMax(f32)) it.cooldown = std.math.clamp(wait / @max(sp.cooldown, 0.1), 0, 1);
                add(items, &n, it);
            };
        },
        .orders => {
            add(items, &n, paletteItem("b_back", "Back", .{ .order = .back }));
            if (any_ship) add(items, &n, paletteItem("b_move", "Move", .{ .order = .move }));
            if (any_armed) add(items, &n, paletteItem("b_attack", "Attack", .{ .order = .attack }));
            if (any_ship) {
                add(items, &n, paletteItem("b_guard", "Guard", .{ .order = .guard }));
                add(items, &n, paletteItem("b_patrol", "Patrol", .{ .order = .patrol }));
                add(items, &n, paletteItem("b_scout", "Scout", .{ .order = .scout }));
                if (any_armed) add(items, &n, paletteItem("b_sandd", "Search and destroy", .{ .order = .hunt }));
            }
            if (any_ship) add(items, &n, paletteItem("b_repair", "Repair", .{ .order = .repair_dock }));
            if (any_ship) add(items, &n, mark(paletteItem("b_superRepair", "Priority repair", .{ .order = .priority_repair }), if (lead) |l| l.priority_repair else false));
            if (any_mender) add(items, &n, paletteItem("b_repother", "Repair other", .{ .order = .mend }));
            if (any_decom) add(items, &n, paletteItem("b_decom", "Decommission", .{ .order = .decommission }));
        },
        .alert => {
            add(items, &n, paletteItem("b_back", "Back", .{ .order = .back }));
            const cur: ?sim.Alert = if (lead) |l| l.alert else null;
            add(items, &n, mark(paletteItem("b_galert", "Green alert", .{ .order = .alert_green }), cur == .green));
            add(items, &n, mark(paletteItem("b_yalert", "Yellow alert", .{ .order = .alert_yellow }), cur == .yellow));
            add(items, &n, mark(paletteItem("b_ralert", "Red alert", .{ .order = .alert_red }), cur == .red));
        },
        .formations => {
            add(items, &n, paletteItem("b_back", "Back", .{ .order = .back }));
            const f = selectionFormation(m);
            add(items, &n, mark(paletteItem("b_form4", "Loose", .{ .order = .form_loose }), f == .loose));
            add(items, &n, mark(paletteItem("b_form1", "Column", .{ .order = .form_column }), f == .column));
            add(items, &n, mark(paletteItem("b_form2", "Sheet", .{ .order = .form_sheet }), f == .sheet));
            add(items, &n, mark(paletteItem("b_form3", "Cross", .{ .order = .form_cross }), f == .cross));
            add(items, &n, mark(paletteItem("b_formx", "X", .{ .order = .form_x }), f == .x));
            add(items, &n, mark(paletteItem("b_formwall", "Wall", .{ .order = .form_wall }), f == .wall));
            // Attack patterns (SET_ATTACK_MODE), for armed ships.
            if (any_armed) {
                const am: ?sim.AttackMode = if (lead) |l| l.attack_mode else null;
                add(items, &n, mark(paletteItem("b_attack", "Attack: direct", .{ .order = .atk_direct }), am == .direct));
                add(items, &n, mark(paletteItem("b_fclover", "Attack: cloverleaf", .{ .order = .atk_clover }), am == .cloverleaf));
                add(items, &n, mark(paletteItem("b_fcircle", "Attack: circle", .{ .order = .atk_circle }), am == .circle));
                add(items, &n, mark(paletteItem("b_farrow", "Attack: flyby", .{ .order = .atk_flyby }), am == .flyby));
            }
        },
        .trade => if (trade_station) {
            add(items, &n, paletteItem("b_back", "Back", .{ .order = .back }));
            // Buying needs a race that may trade (TradingStation::
            // BuyResource; the Borg may not).
            const no_buy = !m.world.race_crew[@intCast(std.math.clamp(single.?.team, 0, sim.economy.max_teams - 1))].can_trade;
            var bd = paletteItem("b_buydil", "Buy dilithium", .{ .order = .buy_dilithium });
            bd.dim = no_buy;
            bd.number = sim.World.exchangeButtonNumber(true);
            add(items, &n, bd);
            var bm = paletteItem("b_buymet", "Buy metal", .{ .order = .buy_metal });
            bm.dim = no_buy;
            bm.number = sim.World.exchangeButtonNumber(true);
            add(items, &n, bm);
            var sd = paletteItem("b_selldil", "Sell dilithium", .{ .order = .sell_dilithium });
            sd.number = sim.World.exchangeButtonNumber(false);
            add(items, &n, sd);
            var sm = paletteItem("b_sellmet", "Sell metal", .{ .order = .sell_metal });
            sm.number = sim.World.exchangeButtonNumber(false);
            add(items, &n, sm);
        } else {
            add(items, &n, paletteItem("b_back", "Back", .{ .order = .back }));
            add(items, &n, paletteItem("b_strade", "Start trade", .{ .order = .start_trade }));
            add(items, &n, paletteItem("b_etrade", "End trade", .{ .order = .end_trade }));
            // What the cargo ships load at their own trading station:
            // resources (delivered to the other station's team) or trade
            // goods (sold there for latinum).
            const cur: ?sim.TradeCargo = if (lead) |l| l.trade_next else null;
            add(items, &n, mark(paletteItem("b_trad_dil", "Trade dilithium", .{ .order = .trade_dilithium }), cur == .dilithium));
            add(items, &n, mark(paletteItem("b_trad_lat", "Trade latinum", .{ .order = .trade_latinum }), cur == .latinum));
            add(items, &n, mark(paletteItem("b_trad_met", "Trade metal", .{ .order = .trade_metal }), cur == .metal));
            add(items, &n, mark(paletteItem("b_tradcrew", "Trade crew", .{ .order = .trade_crew }), cur == .crew));
            add(items, &n, mark(paletteItem("b_trad_off", "Trade goods", .{ .order = .trade_goods }), cur == .goods));
        },
        // The AI menu's grid (preferredPosition): alert levels on the
        // first row, movement autonomy on the second, special weapons on
        // the third.
        .ai => {
            add(items, &n, paletteItem("b_back", "Back", .{ .order = .back }));
            if (any_ship) {
                const cur: ?sim.Alert = if (lead) |l| l.alert else null;
                add(items, &n, mark(paletteItem("b_galert", "Green alert", .{ .order = .alert_green }), cur == .green));
                add(items, &n, mark(paletteItem("b_yalert", "Yellow alert", .{ .order = .alert_yellow }), cur == .yellow));
                add(items, &n, mark(paletteItem("b_ralert", "Red alert", .{ .order = .alert_red }), cur == .red));
            }
            const mv: ?sim.Autonomy = if (lead) |l| l.move_autonomy else null;
            const sw: ?sim.SpecialAutonomy = if (lead) |l| l.special_autonomy else null;
            add(items, &n, mark(paletteItem("b_moveLow", "Movement autonomy: low", .{ .order = .move_low }), mv == .low));
            add(items, &n, mark(paletteItem("b_moveMed", "Movement autonomy: medium", .{ .order = .move_med }), mv == .medium));
            add(items, &n, mark(paletteItem("b_moveHigh", "Movement autonomy: high", .{ .order = .move_high }), mv == .high));
            add(items, &n, mark(paletteItem("b_swNone", "Special weapons: off", .{ .order = .sw_none }), sw == .none));
            add(items, &n, mark(paletteItem("b_swMed", "Special weapons: medium", .{ .order = .sw_med }), sw == .medium));
            add(items, &n, mark(paletteItem("b_swHigh", "Special weapons: high", .{ .order = .sw_high }), sw == .high));
        },
        .build => if (prod) |e| if (pt) |t| {
            add(items, &n, paletteItem("b_back", "Back", .{ .order = .back }));
            for (t.build_items, 0..) |item, i| {
                // Items the tech tree rules out are left out; the rest
                // close up.
                const owner = sim.World.builderTeam(e);
                if (!m.world.techPossible(owner, item)) continue;
                const bt = state.types.get(item) catch continue;
                // Research done: the pod's button goes.
                if (bt.research_pod and m.world.podResearched(e.id, bt)) continue;
                var sb: [48]u8 = undefined;
                var it = paletteItem(buttonSprite(&sb, item), if (bt.unit_name.len > 0) bt.unit_name else item, .{ .build = i });
                it.setHotkey("bc_", item);
                const cost = sim.World.costOfPub(bt);
                it.cost = cost;
                // Unaffordable items stay usable: they wait in the queue,
                // or are checked when the construction ship arrives.
                it.dim = !m.world.techAllows(owner, item) or
                    (bt.kind == .planet_shield and !sim.World.shieldBuildable(e)) or
                    // Being researched.
                    (bt.research_pod and e.queues(bt));
                add(items, &n, it);
            }
            if (facility and single != null) {
                var it = paletteItem("b_cancel", "Cancel build", .{ .order = .cancel_last });
                it.dim = e.queueLen() == 0;
                add(items, &n, it);
            }
        },
    }
    return n;
}

pub fn drawPalette(m: *MapState, hd: *render.hud.Hud, u: *render.ui.Ui) void {
    if (m.selection.items.len == 0) {
        state.palette_menu = .root;
        return;
    }
    const first = &m.world.entities.items[m.placed.items[m.selection.items[0]].entity];
    if (sim.World.ownerTeam(first) != 1) return;
    // Stations still being built have no action menu.
    if (ownSelected(m).len == 0) return;
    if (first.id != state.palette_owner or m.selection.items.len != state.palette_count) {
        state.palette_owner = first.id;
        state.palette_count = m.selection.items.len;
        state.palette_menu = .root;
        // The popup palette opens where the selection was made.
        state.popup_at = popupAtMouse(u);
    }

    var items: [30]PaletteItem = undefined;
    var n = paletteItems(m, state.palette_menu, &items);
    if (n == 0 and state.palette_menu != .root) {
        state.palette_menu = .root;
        n = paletteItems(m, .root, &items);
    }
    if (n == 0) return;

    const cell = hd.rect("paletteSingleButtonArea") orelse render.ui.Rect{ .x = 0, .y = 0, .w = 80, .h = 80 };
    const gap = hd.number("paletteSingleButtonGap") orelse 2;
    // Mode 1 (placement A) grows upward from above the info panel; the
    // popup (mode 0, mUpdateButtonsAndPosition 0x4fc670) is paletteWidth
    // columns growing down from where it opened, kept on screen, and
    // follows the mouse rather than the panels.
    const popup = state.palette_popup;
    const cols: usize = @intFromFloat(@max(hd.number(if (popup) "paletteWidth" else "staticPaletteWidthA") orelse @as(f32, if (popup) 3 else 10), 1));
    const rows = (n + cols - 1) / cols;
    var x0 = hd.number("popupPaletteXA") orelse 355;
    var y_first = hd.number("popupPaletteYA") orelse 825;
    if (popup) {
        const pw = @as(f32, @floatFromInt(@min(n, cols))) * (cell.w + gap);
        const ph = @as(f32, @floatFromInt(rows)) * (cell.h + gap);
        x0 = std.math.clamp(state.popup_at[0], 0, @max(hd.screen[0] - pw, 0));
        y_first = std.math.clamp(state.popup_at[1], 0, @max(hd.screen[1] - ph, 0));
    }
    const step_y: f32 = if (popup) cell.h + gap else -(cell.h + gap);
    const y_top = if (popup) y_first else y_first - @as(f32, @floatFromInt(rows - 1)) * (cell.h + gap);
    // Wide windows: the fixed bar starts at the info panel's left end,
    // which moved out to meet the minimap (drawGameHud's info_extra).
    const anchors_saved = u.anchor_count;
    const offset_saved = u.offset;
    if (!popup and u.anchor_count > 0) u.offset[0] = 0;
    u.anchor_count = 0;
    // Clicks between the buttons stay in the palette.
    {
        const used = @min(n, cols);
        const p0 = u.toWindow(x0, y_top);
        const pw = @as(f32, @floatFromInt(used)) * (cell.w + gap);
        const ph = @as(f32, @floatFromInt(rows)) * (cell.h + gap);
        addButton(.{ .x = p0[0], .y = p0[1], .w = pw * u.scale, .h = ph * u.scale, .action = .panel });
    }
    var hover: ?usize = null;
    var hover_pos: [2]f32 = .{ 0, 0 };
    for (items[0..n], 0..) |*it, i| {
        const col: f32 = @floatFromInt(i % cols);
        const row: f32 = @floatFromInt(i / cols);
        const dst: render.ui.Rect = .{ .x = x0 + col * (cell.w + gap), .y = y_first + row * step_y, .w = cell.w, .h = cell.h };
        const p0 = u.toWindow(dst.x, dst.y);
        const wr: HudButton = .{ .x = p0[0], .y = p0[1], .w = dst.w * u.scale, .h = dst.h * u.scale, .action = it.action };
        const hot = wr.contains(state.mouse[0], state.mouse[1]);
        if (hot) {
            hover = i;
            hover_pos = .{ dst.x, y_top };
        }
        // A button that is on (a lit toggle such as Recrew, or an order
        // waiting for its target) lights up: StandardButton::Render
        // (0x50b7c0) tints it with button.odf's colorActive for button
        // state 2, ahead of mouse over; otherwise colorMouseOver,
        // colorNormal, or colorDisabled when it cannot be used.
        const on = it.selected or switch (it.action) {
            .order => |o| state.pending_order == o,
            .special => |sp| state.targeting == sp,
            else => false,
        };
        const tint = if (on) activeTint() else if (it.dim) disabledTint() else buttonTint(hot);
        if (!hd.drawSprite(u, it.sprite(), dst, tint)) {
            u.fillWindow(&hd.white, wr.x, wr.y, wr.w, wr.h, .{ 0.1, 0.12, 0.3, 0.85 });
            hd.text(u, 13, dst.x + 4, dst.y + 4, tint, it.label);
        }
        if (it.cooldown > 0) u.fillWindow(&hd.white, wr.x, wr.y, wr.w, wr.h * it.cooldown, .{ 0, 0, 0, 0.6 });
        // The exchange rate, in white in the default font, centred along
        // the bottom 4 pixels above the button's foot (DrawLabel justify
        // 6: horizontal 2 centred, vertical 1 bottom).
        if (it.number) |v| {
            var nb: [16]u8 = undefined;
            const str = std.fmt.bufPrint(&nb, "{d}", .{v}) catch "";
            hd.text(u, exchange_text_size, dst.x + (dst.w - hd.textWidth(exchange_text_size, str)) / 2, dst.y + dst.h - 4 - exchange_text_size, .{ 1, 1, 1, 1 }, str);
        }
        addButton(wr);
    }
    u.anchor_count = anchors_saved;
    u.offset = offset_saved;
    // The tooltip (name, then cost) after the game's tooltip delay.
    if (hover) |i| {
        const it = &items[i];
        paletteTooltip(hd, u, it, hoverTime(100 + @as(u32, @intCast(i)), true));
    } else if (state.hover_id >= 100 and state.hover_id < 200) state.hover_id = 0;
}

/// A palette button's tooltips. Orders: their command ODF's tooltip and
/// verbose strings (ControlButton::GetTooltip, CommandInfoClass::
/// ButtonText). Build items and special weapons (ModeInfo::ButtonText
/// 0x4e6ca0, ButtonVerbose 0x4e72b0): "<tooltip>: <hotkeyLabel>", then
/// the cost; the verbose one has the verboseTooltip between them.
pub fn paletteTooltip(hd: *render.hud.Hud, u: *const render.ui.Ui, it: *const PaletteItem, hover: f32) void {
    if (hover < tooltipDelay(hd)) return;
    var cb: [160]u8 = undefined;
    const cost_line: []const u8 = if (it.cost) |c| costText(&cb, c) else "";
    const hk = it.hotkey();
    const is_mode = std.mem.startsWith(u8, hk, "bc_") or std.mem.startsWith(u8, hk, "wc_");
    const keys = if (is_mode) odfTipKeys(hk[3..]) else commandTipKeys(it.sprite());
    var tb: [160]u8 = undefined;
    var title: []const u8 = if (keys.tip.len > 0) uiString(keys.tip, it.label) else it.label;
    if (is_mode and keys.hotkey.len > 0) {
        title = std.fmt.bufPrint(&tb, "{s}{s} {s}", .{ title, uiString("GUI_CP_TOOLTIP_SEPARATE", ":"), uiString(keys.hotkey, "") }) catch title;
    }
    const verbose: []const u8 = if (keys.verbose.len > 0) uiString(keys.verbose, "") else "";
    var short: [2][]const u8 = undefined;
    var ns: usize = 0;
    short[ns] = title;
    ns += 1;
    if (cost_line.len > 0) {
        short[ns] = cost_line;
        ns += 1;
    }
    var long: [4 + 16][]const u8 = undefined;
    var nl: usize = 0;
    var hb: [160]u8 = undefined;
    if (verbose.len > 0) {
        if (is_mode) {
            long[nl] = title;
            nl += 1;
        }
        long[nl] = verbose;
        nl += 1;
        if (cost_line.len > 0) {
            long[nl] = cost_line;
            nl += 1;
        }
        // ModeInfo::ButtonVerbose ends with TechnologyTree::
        // ShowDependencies for the player's team: "<name> needs:" and what
        // is still missing, one per line (not for ship upgrades, the
        // pod's isShipUpgrade, TechItem +0x48).
        if (is_mode) if (state.map) |*m| {
            const odf = hk[3..];
            const upgrade = if (state.types.get(odf)) |bt| bt.ship_upgrade else |_| false;
            var needs: [16][]const u8 = undefined;
            const n = if (upgrade) 0 else m.world.techNeeds(1, odf, &needs);
            if (n > 0) {
                long[nl] = std.fmt.bufPrint(&hb, "{s} {s}", .{ techItemName(odf), uiString("GUI_CP_REQUIRE", "needs:") }) catch "";
                nl += 1;
                for (needs[0..@min(n, long.len - nl)]) |need| {
                    long[nl] = techItemName(need);
                    nl += 1;
                }
            }
        };
    }
    showTooltip(hd, u, hover, short[0..ns], long[0..nl]);
}

/// A build button's cost as ModeInfo::ButtonText (0x4e6ca0) writes it:
/// each resource that costs something as "<amount> <first letter of its
/// name>", the first after GUI_CP_START_EXTRA, the others after
/// GUI_CP_AMOUNT_SEPARATE, closed by GUI_CP_END_EXTRA: "( 750 m / 500 l
/// / 200 c / 10 o )" in English.
pub fn costText(buf: []u8, c: sim.economy.Resources) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    const parts = [_]struct { f32, []const u8, []const u8 }{
        .{ c.dilithium, "GUI_CP_DILITHIUM_RES", "dilithium" },
        .{ c.metal, "GUI_CP_METAL_RES", "metal" },
        .{ c.latinum, "GUI_CP_LATINUM_RES", "latinum" },
        .{ c.biomatter, "GUI_CP_BIOMATTER_RES", "bio-matter" },
        .{ c.crew, "GUI_CP_CREW_RES", "crew" },
        .{ c.officers, "GUI_CP_OFFICERS_RES", "officer(s)" },
    };
    var first = true;
    for (parts) |p| {
        if (p[0] < 1) continue;
        const name = uiString(p[1], p[2]);
        const prefix = if (first) uiString("GUI_CP_START_EXTRA", "(") else uiString("GUI_CP_AMOUNT_SEPARATE", "/");
        first = false;
        w.print("{s} {d:.0} {c} ", .{ prefix, @floor(p[0]), if (name.len > 0) name[0] else '?' }) catch break;
    }
    if (first) return "";
    w.print("{s}", .{uiString("GUI_CP_END_EXTRA", ")")}) catch {};
    return w.buffered();
}

/// tooltipBackgroundColor from the layout (the game's default otherwise).
pub fn tooltipColour(hd: *const render.hud.Hud) [3]f32 {
    const toks = hd.layout.getList("tooltipBackgroundColor");
    var c: [3]f32 = .{ 0.44, 0.04, 0.04 };
    if (toks.len >= 3) for (&c, toks[0..3]) |*v, t| {
        v.* = armada.odf.parseFloat(t.text) orelse v.*;
    };
    return c;
}

pub const Rect0: render.ui.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };

/// SetGameOverMessage (0x47d1e0): OverlayText at (600, 250) on the
/// 1600x1200 screen, left-justified, white, in the title font.
pub fn drawGameEndText(w: f32, h: f32) void {
    if (state.game_end_text.len == 0) return;
    if (state.hud) |*hd| {
        const u = &state.hud_ui;
        u.begin(w, h);
        hd.text(u, 30, 600, 250, .{ 1, 1, 1, 1 }, state.game_end_text);
    } else {
        sdtx.color3f(1, 1, 1);
        textAt(600.0 / 1600.0 * w, 250.0 / 1200.0 * h);
        sdtx.print("{s}", .{state.game_end_text});
    }
}

/// A bar: `frac` of `area` filled with `color` over a dark background.
pub fn bar(hd: *render.hud.Hud, u_in: *const render.ui.Ui, area: render.ui.Rect, frac: f32, color: [4]f32) void {
    const f = std.math.clamp(frac, 0, 1);
    // Both parts move with the whole bar in a spread panel.
    const pin = u_in.pinned(area.x + area.w / 2, area.y + area.h / 2);
    const u = &pin;
    u.draw(&hd.white, area, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .{ 0.05, 0.08, 0.05, 0.9 });
    u.draw(&hd.white, .{ .x = area.x, .y = area.y, .w = area.w * f, .h = area.h }, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, color);
}

/// The game's construction bar (infoSingleConstructionBar sprite): the
/// whole bar in the disabled colour, the done part in the bar colour.
pub fn constructionBar(hd: *render.hud.Hud, u: *const render.ui.Ui, area: render.ui.Rect, frac: f32) void {
    const name = spriteKey(hd, "infoSingleConstructionBar", "large_construction_bar");
    const off = hd.colour("infoSingleConstructionBarDisableColor", .{ 0.3, 0.3, 0.3 });
    const on = hd.colour("infoSingleConstructionBarColor", .{ 1, 0.6, 0.2 });
    if (!hd.drawSprite(u, name, area, .{ off[0], off[1], off[2], 1 })) {
        bar(hd, u, area, frac, .{ on[0], on[1], on[2], 1 });
        return;
    }
    _ = hd.drawSpritePart(u, name, area, frac, .{ on[0], on[1], on[2], 1 });
}

/// Construction progress (0..1) of station `id` a construction ship is
/// building.
pub fn stationProgress(id: u32) ?f32 {
    const m = if (state.map) |*mm| mm else return null;
    const st = m.world.get(id) orelse return null;
    return st.construction;
}

/// The sprite name a layout key holds ("infoSingleConstructionBar" =
/// "large_construction_bar"), else `fallback`.
pub fn spriteKey(hd: *const render.hud.Hud, key: []const u8, fallback: []const u8) []const u8 {
    const toks = hd.layout.getFirstList(key);
    if (toks.len == 0) return fallback;
    return std.mem.trim(u8, toks[0].text, "\"");
}

pub fn hullColor(frac: f32) [4]f32 {
    return if (frac > 0.5) .{ 0.2, 0.9, 0.3, 1 } else if (frac > 0.25) .{ 1, 0.85, 0.2, 1 } else .{ 1, 0.25, 0.2, 1 };
}

pub fn offset(panel: render.ui.Rect, r: render.ui.Rect) render.ui.Rect {
    return .{ .x = panel.x + r.x, .y = panel.y + r.y, .w = r.w, .h = r.h };
}
