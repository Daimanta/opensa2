//! One frame: the simulation steps, interpolation, then drawing the mission.

const std = @import("std");
const Io = std.Io;
const sokol = @import("sokol");
const sg = sokol.gfx;
const sapp = sokol.app;
const sglue = sokol.glue;
const sdtx = sokol.debugtext;
const armada = @import("armada");
const render = @import("render");
const math = armada.math;
const sim = armada.sim;
const build_options = @import("build_options");
const state = &@import("state.zig").state;
const link = &@import("link.zig").link;
const MapState = @import("state.zig").MapState;
const MissionRun = @import("state.zig").MissionRun;
const announceShortfalls = @import("sound.zig").announceShortfalls;
const applyOverview = @import("camera.zig").applyOverview;
const buildSky = @import("models.zig").buildSky;
const buildStars = @import("models.zig").buildStars;
const cameraKeys = @import("camera.zig").cameraKeys;
const collectChunks = @import("effects.zig").collectChunks;
const collectHitSparks = @import("effects.zig").collectHitSparks;
const collectMotionFx = @import("effects.zig").collectMotionFx;
const collectShieldHits = @import("effects.zig").collectShieldHits;
const drawChatDisplay = @import("chat.zig").drawChatDisplay;
const drawChatLine = @import("chat.zig").drawChatLine;
const drawCursor = @import("hud.zig").drawCursor;
const drawGameEndText = @import("hud.zig").drawGameEndText;
const drawGameHud = @import("hud.zig").drawGameHud;
const drawWorld = @import("draw.zig").drawWorld;
const endMissionAfterOutcome = @import("setup.zig").endMissionAfterOutcome;
const endSkirmishAfterOutcome = @import("setup.zig").endSkirmishAfterOutcome;
const feedDirector = @import("cutscene.zig").feedDirector;
const loadingFrame = @import("setup.zig").loadingFrame;
const modelColour = @import("models.zig").modelColour;
const openStartObjectives = @import("panels.zig").openStartObjectives;
const perfFrame = @import("chat.zig").perfFrame;
const pickShip = @import("input.zig").pickShip;
const playAnnouncements = @import("sound.zig").playAnnouncements;
const playWorldSounds = @import("sound.zig").playWorldSounds;
const printSelected = @import("input.zig").printSelected;
const project = @import("draw.zig").project;
const scrollOverview = @import("camera.zig").scrollOverview;
const stepAsteroidFields = @import("asteroids.zig").stepAsteroidFields;
const syncSpawned = @import("models.zig").syncSpawned;
const textAt = @import("hud.zig").textAt;
const updateChunks = @import("effects.zig").updateChunks;
const updateCineMovie = @import("cutscene.zig").updateCineMovie;
const updateDamageEffects = @import("effects.zig").updateDamageEffects;
const updateDeaths = @import("effects.zig").updateDeaths;
const updateFogMemory = @import("draw.zig").updateFogMemory;
const updateMissionCamera = @import("camera.zig").updateMissionCamera;
const updatePortrait = @import("cutscene.zig").updatePortrait;
const updateWhere = @import("input.zig").updateWhere;
const viewProjection = @import("camera.zig").viewProjection;
const worldHardpoint = @import("models.zig").worldHardpoint;
const worldHardpointDir = @import("models.zig").worldHardpointDir;

pub fn onFrame() callconv(.c) void {
    state.time += @floatCast(sapp.frameDuration());
    if (state.perf) perfFrame();
    if (state.loading != null) {
        loadingFrame();
        return;
    }
    if (state.animate) state.anim_time += @floatCast(sapp.frameDuration());
    var models = state.models.valueIterator();
    while (models.next()) |entry| if (entry.*) |m| {
        for (m.chain_matrices, m.chains) |*cm, c| cm.* = c.matrix(state.anim_time);
    };
    if (state.map) |*m| {
        const before = m.world.tick;
        stepSimulation(m, @floatCast(sapp.frameDuration()));
        if (state.animate and !state.paused) stepAsteroidFields(m, @floatCast(sapp.frameDuration()));
        scrollOverview(@floatCast(@min(sapp.frameDuration(), 0.25)));
        cameraKeys(@floatCast(@min(sapp.frameDuration(), 0.25)));
        applyOverview();
        if (m.world.tick != before) {
            playWorldSounds(m);
            feedDirector(m);
        }
        playAnnouncements(m);
        endMissionAfterOutcome(m);
        endSkirmishAfterOutcome(m);
    }
    if (state.audio) |*a| a.update();
    const w = sapp.widthf();
    const h = sapp.heightf();
    if (state.map) |*m| if (state.mission == null or !state.mission.?.game.presentation.cineractive) updatePortrait(m, @floatCast(sapp.frameDuration()));
    if (state.map) |*m| updateWhere(m);
    // Nothing is explored while a cutscene runs (the game's shroud keeps
    // what the intro fleet flies past unexplored), but what is in sight
    // now is still tracked: the fog of war applies to cutscenes too.
    const in_cutscene = if (state.mission) |run| run.game.presentation.cineractive else false;
    // Nor before a mission's first tick: the game runs the script before
    // the world (Program::GameProcess), so the scan that explores comes
    // after the script has started the opening cineractive. Until then
    // the units still stand where the intro places them (fed01's
    // Enterprise group far from the base).
    const started = if (state.map) |*m| state.mission == null or m.world.tick > 0 else true;
    const explore = !in_cutscene and started;
    if (state.map) |*m| if (state.hud != null) state.minimap.update(m, @floatCast(sapp.frameDuration()), explore);
    if (state.map) |*m| if (explore) updateFogMemory(m);
    var action: sg.PassAction = .{};
    action.colors[0] = .{ .load_action = .CLEAR, .clear_value = .{ .r = 0.01, .g = 0.012, .b = 0.03, .a = 1 } };
    sg.beginPass(.{ .action = action, .swapchain = sglue.swapchain() });

    const view_proj = viewProjection(w, h);

    if (state.map) |*m| {
        const sky_proj = state.renderer.projection(std.math.degreesToRadians(45), w / @max(h, 1), 10, 100_000);
        drawWorld(m, state.camera.view(), view_proj, sky_proj, true);
    }

    sdtx.canvas(w / 2, h / 2);
    sdtx.origin(1, 1);
    sdtx.font(0);
    if (state.mission) |run| {
        updateMissionCamera(run, @floatCast(sapp.frameDuration()));
        drawMission(run, w, h);
    } else if (state.map) |*m| {
        drawGameHud(m, view_proj, w, h);
        // A skirmish's chat line (a mission draws its own in drawMission).
        if (state.chat) |line| drawChatLine(&line, w, h);
        drawChatDisplay(w, h);
        drawGameEndText(w, h);
    }
    sdtx.origin(1, 4);
    sdtx.color3f(1, 0.85, 0.4);
    if (build_options.debug) {
        state.dev_note_time = @max(state.dev_note_time - @as(f32, @floatCast(sapp.frameDuration())), 0);
        if (state.dev_note_time > 0) sdtx.print("{s}\n", .{state.dev_note[0..state.dev_note_len]});
        const d = state.dev;
        if (d.peace or d.god or d.fast or d.tech_all or d.reveal) sdtx.print("dev:{s}{s}{s}{s}{s}\n", .{
            if (d.peace) " peace" else "",      if (d.god) " god" else "",       if (d.fast) " fast" else "",
            if (d.tech_all) " techall" else "", if (d.reveal) " reveal" else "",
        });
    }
    if (state.show_debug) sdtx.print("{s}  ({d}/{d})\n", .{ state.maps[state.index], state.index + 1, state.maps.len });
    if (state.show_debug) if (state.map) |m| {
        sdtx.color3f(0.8, 0.85, 1);
        sdtx.print("{s}  mission: {s}  background: {s}\n", .{ m.name, m.mission, m.background });
        sdtx.print("{d} objects: {d} with models, {d} markers;  {d} paths\n", .{
            m.object_count, m.placed.items.len, state.without_model, m.path_count,
        });
        sdtx.print("textures missing so far: {d}\n", .{state.renderer.missing_textures});
        sdtx.color3f(0.6, 1, 0.6);
        sdtx.print("sim tick {d} ({d:.1} s)  hash {x:0>16}  selected {d}{s}\n", .{
            m.world.tick,                         @as(f32, @floatFromInt(m.world.tick)) * sim.dt,
            m.world.hash(),                       m.selection.items.len,
            if (state.paused) "  PAUSED" else "",
        });
        sdtx.print("shots in flight {d}  destroyed {d}  built {d}\n", .{ m.world.shots.items.len, m.world.destroyed.items.len, m.world.built_count });
        const r = m.world.teams[1];
        sdtx.color3f(0.6, 0.9, 1);
        sdtx.print("team 1: dilithium {d:.0}  metal {d:.0}  latinum {d:.0}  biomatter {d:.0}  crew {d:.0}  officers {d:.0}\n", .{ r.dilithium, r.metal, r.latinum, r.biomatter, r.crew, r.officers });
        if (state.build_message.len > 0) sdtx.print("{s}\n", .{state.build_message});
        if (state.placing) |pl| {
            sdtx.color3f(1, 1, 0.4);
            sdtx.print("click where to build {s} (right-click cancels)\n", .{pl.item});
        }
        if (pickShip(&m)) |i| {
            const he = m.world.entities.items[m.placed.items[i].entity];
            const ht = he.object_type;
            sdtx.color3f(0.75, 0.75, 0.75);
            sdtx.print("under mouse: {s} ({s}, team {d}, {t})\n", .{
                if (ht != null and ht.?.unit_name.len > 0) ht.?.unit_name else he.odf, he.odf, he.team, if (ht) |t| t.kind else .other,
            });
        }
        if (m.selection.items.len == 1) printSelected(&m, m.selection.items[0]);
    };
    if (build_options.debug and state.error_len > 0) {
        sdtx.color3f(1, 0.4, 0.3);
        sdtx.print("{s}\n", .{state.error_text[0..state.error_len]});
    }
    if (state.show_help) {
        sdtx.color3f(0.55, 0.6, 0.7);
        sdtx.print("left-drag: select box   right-drag: rotate   middle/shift+right-drag: pan   wheel: zoom\n", .{});
        sdtx.print("left/right: map  Ctrl+Shift+ M: models  S: sprites  P: paths  K: markers  B: background  A: animation\n", .{});
        sdtx.print("Ctrl+Shift+H: help  Ctrl+Shift+D: debug text  Ctrl+V: reset camera  F11/Alt+Enter: fullscreen  Esc: quit\n", .{});
        sdtx.print("Shift+1-8: special weapon (aimed at the object under the mouse)\n", .{});
        sdtx.print("builder selected: 1-9 build item (construction ship: then click the site), Backspace cancel last\n", .{});
        sdtx.print("click: select (shift adds)  right-click: move / attack / mine  Ctrl+A: all team-1 ships  game hotkeys: Input.map  Space: skip cutscene  Pause: pause\n", .{});
    }
    drawCursor(w, h);
    sdtx.draw();
    sg.endPass();
    sg.commit();
}

/// Storm3D map space (BZN, simulation) to our right-handed render space.
/// A level frame at `pos` (game coordinates) facing `h` (0 = +z), in
/// render space.
pub fn stationFrame(pos: [3]f32, h: f32) math.Mat4 {
    const t: [12]f32 = .{ @cos(h), 0, -@sin(h), 0, 1, 0, @sin(h), 0, @cos(h), pos[0], pos[1], pos[2] };
    return math.fromStorm3D(t);
}

pub fn toRender(p: [3]f32) math.Vec3 {
    return .{ p[0], p[1], -p[2] };
}

pub fn savePoses(m: *MapState) void {
    for (m.world.entities.items, m.prev.items) |e, *p| p.* = .{ .position = e.position, .heading = e.heading, .pitch = e.pitch };
}

/// Objects a script moved in one jump this tick show at once where they
/// went, instead of streaking there between ticks (and dragging a
/// cutscene camera that follows or looks at them across the map).
pub fn snapTeleported(m: *MapState) void {
    for (m.world.entities.items, 0..) |*e, i| if (e.teleported) {
        e.teleported = false;
        if (i < m.prev.items.len) m.prev.items[i] = .{ .position = e.position, .heading = e.heading, .pitch = e.pitch };
    };
}

pub fn stepSimulation(m: *MapState, frame_seconds: f32) void {
    if (!state.paused) {
        // The game speed setting scales game time (getGameSpeedModifier:
        // speed / 3, real time in cutscenes). Only in a game: the viewer
        // runs at real time.
        const cutscene = if (state.mission) |run| run.game.presentation.cineractive else false;
        const factor: f32 = if (state.overview.enabled and !cutscene) link.settings.speedFactor() else 1;
        m.accumulator += @min(frame_seconds, 0.25) * factor;
        while (m.accumulator >= sim.dt) {
            savePoses(m);
            // The mission script runs before the world each step, as in
            // Program::GameProcess (CCA_character_update, then Simulate):
            // its setup (relations, orders, teleports) is in place before
            // anything moves or fires.
            if (state.mission) |run| {
                run.game.update();
                run.mission.update(sim.dt);
            }
            snapTeleported(m);
            if (build_options.debug) m.world.dev = state.dev;
            m.world.hardpoint_at = worldHardpoint;
            m.world.hardpoint_dir = worldHardpointDir;
            const step_start = if (state.perf) std.Io.Clock.awake.now(state.io).nanoseconds else 0;
            m.world.step();
            if (state.perf) {
                const took = std.Io.Clock.awake.now(state.io).nanoseconds - step_start;
                state.perf_steps += 1;
                state.perf_step_total += took;
                state.perf_step_worst = @max(state.perf_step_worst, took);
            }
            announceShortfalls(m);
            collectShieldHits(m);
            collectHitSparks(m);
            collectMotionFx(m);
            collectChunks(m);
            m.accumulator -= sim.dt;
        }
    }
    if (!state.paused) {
        const fdt = @min(frame_seconds, 0.25) * (if (state.overview.enabled) link.settings.speedFactor() else 1);
        updateChunks(fdt);
        updateDeaths(m, fdt);
    }
    syncSpawned(m);
    // Captured ships change colour: with their team, or in campaigns
    // with the race they take from their captors.
    for (m.placed.items) |*pl| {
        pl.team = modelColour(m, &m.world.entities.items[pl.entity]);
    }
    updateDamageEffects(m);
    // Forget destroyed objects in the selection.
    var k: usize = 0;
    while (k < m.selection.items.len) {
        // A colony ship going down into its planet leaves the selection:
        // it takes no more orders.
        const se = &m.world.entities.items[m.placed.items[m.selection.items[k]].entity];
        if (se.alive and se.duty != .land) k += 1 else _ = m.selection.orderedRemove(k);
    }
    // Interpolate between the last two ticks for smooth motion.
    const alpha = m.accumulator / sim.dt;
    m.alpha = alpha;
    for (m.placed.items) |*p| {
        const e = m.world.entities.items[p.entity];
        // Ships, and planet bases circling their planet.
        if (!p.mobile and e.orbit == null) continue;
        if (!e.alive) continue;
        const prev = m.prev.items[p.entity];
        var pos: [3]f32 = undefined;
        for (0..3) |i| pos[i] = prev.position[i] + (e.position[i] - prev.position[i]) * alpha;
        var dh = e.heading - prev.heading;
        while (dh > std.math.pi) dh -= std.math.tau;
        while (dh < -std.math.pi) dh += std.math.tau;
        const h = prev.heading + dh * alpha;
        const pt = prev.pitch + (e.pitch - prev.pitch) * alpha;
        // Storm3D transform facing `h` (0 = +z), nose up by `pt`: right,
        // up, front, position.
        const cp = @cos(pt);
        const sp = @sin(pt);
        const front: [3]f32 = .{ @sin(h) * cp, sp, @cos(h) * cp };
        const right: [3]f32 = .{ @cos(h), 0, -@sin(h) };
        const up: [3]f32 = .{ front[1] * right[2] - front[2] * right[1], front[2] * right[0] - front[0] * right[2], front[0] * right[1] - front[1] * right[0] };
        const t: [12]f32 = .{ right[0], right[1], right[2], up[0], up[1], up[2], front[0], front[1], front[2], pos[0], pos[1], pos[2] };
        p.matrix = math.mul(math.fromStorm3D(t), math.scaling(p.model.scale));
    }
}

pub fn drawMission(run: *MissionRun, w: f32, h: f32) void {
    const p = &run.game.presentation;
    updateCineMovie(p, @floatCast(@min(sapp.frameDuration(), 0.25)));
    if (state.chat) |line| drawChatLine(&line, w, h);
    drawChatDisplay(w, h);
    if (state.audio) |*a| {
        a.effects_scale = p.sound_scale;
        // AudioMessage (AudioOverlay::Play): speech, at the voice volume.
        for (p.sounds.items) |snd| a.playVoice(snd.file, 1, 0, snd.id);
        for (p.stopped.items) |id| a.stop(id);
        if (p.music) |f| a.playMusic(f);
    }
    p.sounds.clearRetainingCapacity();
    p.stopped.clearRetainingCapacity();
    p.music = null;
    // Starfield_Load_Background_Geometry: a new sky.
    if (p.background) |name| if (state.map) |*m| {
        if (buildSky(m.arena.allocator(), name) catch null) |sky| {
            if (m.sky) |*old| old.deinit(state.gpa);
            m.sky = sky;
        }
    };
    p.background = null;
    if (p.starfield) |name| if (state.map) |*m| {
        if (buildStars(m.arena.allocator(), name, std.hash.Wyhash.hash(0, state.maps[state.index]))) |stars| {
            m.stars.deinit(state.gpa);
            m.stars = stars;
        } else |_| {}
    };
    p.starfield = null;
    // ClearShroud: the explored map starts over.
    if (p.clear_shroud) state.minimap.reset();
    p.clear_shroud = false;
    openStartObjectives(run, p.cineractive);
    if (state.map) |*m| if (!p.cineractive) drawGameHud(m, viewProjection(w, h), w, h);

    const white = if (state.hud) |*hd| &hd.white else null;
    if (white) |wt| {
        // Cutscenes fill the window: the original has no letterbox (it
        // only pillarboxes to 4:3, which we leave out for wide screens).
        if (p.darkness() > 0.001) state.hud_ui.fillWindow(wt, 0, 0, w, h, .{ 0, 0, 0, p.darkness() });
    }
    // Texts (ShowTitle / ShowSubtitle): script coordinates on the game's
    // 1600x1200 2D screen, x -1 = centred (the game uses
    // cfgSCREEN_WIDTH / 2, justified to the centre). Titles are in the
    // title font (FontFinal4 15 at 800 wide: 30 units) in
    // FEDERATION_LIGHT_BLUE (0, 0.5, 1); subtitles in the default font
    // (10 at 800 wide: 20 units), white.
    if (state.hud) |*hd| {
        const u = &state.hud_ui;
        u.begin(w, h);
        for (p.texts.items) |t| {
            const size: f32 = if (t.subtitle) 20 else 30;
            const a = std.math.clamp(t.alpha, 0, 1);
            const color: [4]f32 = if (t.subtitle) .{ 1, 1, 1, a } else .{ 0, 0.5, 1, a };
            const tw = hd.textWidth(size, t.text);
            const x = if (t.x < 0) (hd.screen[0] - tw) / 2 else @as(f32, @floatFromInt(t.x));
            const y = if (t.y < 0) (hd.screen[1] - size) / 2 else @as(f32, @floatFromInt(t.y));
            hd.text(u, size, x, y, color, t.text);
        }
    } else for (p.texts.items) |t| {
        // No game font: the debug font, scaled from the 1600x1200 screen.
        const cols: f32 = @floatFromInt(t.text.len);
        const x = if (t.x < 0) (w - cols * 16) / 2 else @as(f32, @floatFromInt(t.x)) / 1600 * w;
        const y = if (t.y < 0) h / 2 else @as(f32, @floatFromInt(t.y)) / 1200 * h;
        if (t.subtitle) sdtx.color3f(1, 1, 1) else sdtx.color3f(0, 0.5, 1);
        textAt(x, y);
        sdtx.print("{s}", .{t.text});
    }
    if (p.objectives.len > 0) if (state.map) |*m| {
        m.objectives = p.objectives;
    };
    // Each time the script shows or hides the objectives the box opens or
    // closes (ObjectivesDisplay_Set_Visibility -> SetIsHidden), also when
    // the player closed it in between: the scripts show it again after an
    // objective is completed.
    if (p.objectives_calls != run.objectives_calls_seen) {
        run.objectives_calls_seen = p.objectives_calls;
        run.objectives_shown = p.objectives_visible;
        state.show_objectives = p.objectives_visible;
    }
    if (p.team_text.len > 0 and !p.cineractive) {
        sdtx.color3f(0.7, 0.85, 1);
        textAt(16, h * 0.08);
        sdtx.print("{s}", .{p.team_text});
    }
    // ShowTradesTo: what the player's cargo ships have delivered to that
    // team (Team::ShowTradeDataTo), top right as in the game.
    if (p.trade_team > 0 and p.trade_team < sim.economy.max_teams and !p.cineractive) if (state.map) |*m| {
        const sent = m.world.traded[1][@intCast(p.trade_team)];
        const x = w - 16 * 15;
        textAt(x, h * 0.1);
        sdtx.color3f(0.75, 0.75, 0.75);
        sdtx.print("Sent to Team {d}:\n", .{p.trade_team});
        sdtx.color3f(0.5, 0.85, 1);
        sdtx.print("Dilithium: {d:.0}\n", .{sent[0]});
        sdtx.color3f(1, 0.9, 0.2);
        sdtx.print("Latinum: {d:.0}\n", .{sent[1]});
        sdtx.color3f(0.9, 0.9, 0.9);
        sdtx.print("Metal: {d:.0}\n", .{sent[2]});
    };
    if (p.message_left > 0 and p.message.len > 0 and !p.cineractive) {
        if (state.hud) |*hd| hd.hud_white_fill(&state.hud_ui, w * 0.2, h * 0.7, w * 0.6, h * 0.12);
        sdtx.color3f(1, 1, 0.85);
        var lines = std.mem.splitAny(u8, p.message, "\r\n");
        var y = h * 0.7 + 12;
        while (lines.next()) |line| {
            if (std.mem.trim(u8, line, " \t").len == 0) continue;
            textAt(w * 0.2 + 12, y);
            sdtx.print("{s}", .{line[0..@min(line.len, 100)]});
            y += 18;
            if (y > h * 0.82 - 10) break;
        }
    }
    // Minimap pings: a marker over the spot on screen.
    for (p.pings.items) |ping| {
        const sp = project(viewProjection(w, h), toRender(ping.at), w, h) orelse continue;
        sdtx.color3f(1, 0.9, 0.2);
        textAt(sp.x - 8, sp.y - 8);
        sdtx.print("(!)", .{});
    }
    if (p.waiting_for_enter) {
        sdtx.color3f(0.8, 0.9, 1);
        textAt(w / 2 - 15 * 8, h * 0.92);
        sdtx.print("Press Enter to continue", .{});
    }
    // The outcome in debug text is ours (a developer aid), not the game's.
    if (build_options.debug) if (run.game.outcome) |o| {
        sdtx.color3f(if (o.success) 0.5 else 1, if (o.success) 1 else 0.45, 0.45);
        textAt(w / 2 - 12 * 8, h * 0.4);
        sdtx.print("Mission {s}", .{if (o.success) "accomplished" else "failed"});
        if (o.text.len > 0) {
            textAt(w / 2 - @as(f32, @floatFromInt(@min(o.text.len, 80))) * 8, h * 0.4 + 24);
            sdtx.print("{s}", .{o.text});
        }
    };
}
