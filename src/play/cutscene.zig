//! Cutscenes: the director, portraits, fades, Bink movies in a mission.

const std = @import("std");
const sokol = @import("sokol");
const sg = sokol.gfx;
const sglue = sokol.glue;
const armada = @import("armada");
const render = @import("render");
const math = armada.math;
const sim = armada.sim;
const state = &@import("state.zig").state;
const MapState = @import("state.zig").MapState;
const addButton = @import("hud.zig").addButton;
const drawWorld = @import("draw.zig").drawWorld;
const entityPosition = @import("models.zig").entityPosition;
const modelRadius = @import("models.zig").modelRadius;
const offset = @import("hud.zig").offset;
const placedOf = @import("models.zig").placedOf;
const placedPosition = @import("models.zig").placedPosition;
const playerSees = @import("minimap.zig").playerSees;
const shownToPlayer = @import("draw.zig").shownToPlayer;
const spriteKey = @import("hud.zig").spriteKey;
const state_map = @import("models.zig").state_map;
const toRender = @import("frame.zig").toRender;

/// Side of the portrait render target, in pixels.
pub const portrait_size = 512;

/// The portrait panel's render target: colour and depth with the main
/// pass's sample count (the pipelines expect it). Multisampled, it is
/// resolved into a texture the interface draws; with one sample (a host
/// window without MSAA, e.g. the opensa2 shell) the colour image is drawn
/// into directly and is itself the texture.
pub const Portrait = struct {
    color: sg.Image,
    depth: sg.Image,
    resolve: ?sg.Image,
    color_att: sg.View,
    depth_att: sg.View,
    resolve_att: ?sg.View,
    tex: render.ui.Texture,

    pub fn init() Portrait {
        const env = sglue.environment();
        const samples = env.defaults.sample_count;
        const msaa = samples > 1;
        const color = sg.makeImage(.{ .usage = .{ .color_attachment = true }, .width = portrait_size, .height = portrait_size, .pixel_format = env.defaults.color_format, .sample_count = samples, .label = "portrait-color" });
        const depth = sg.makeImage(.{ .usage = .{ .depth_stencil_attachment = true }, .width = portrait_size, .height = portrait_size, .pixel_format = env.defaults.depth_format, .sample_count = samples, .label = "portrait-depth" });
        const resolve: ?sg.Image = if (msaa) sg.makeImage(.{ .usage = .{ .resolve_attachment = true }, .width = portrait_size, .height = portrait_size, .pixel_format = env.defaults.color_format, .sample_count = 1, .label = "portrait" }) else null;
        const shown = resolve orelse color;
        return .{
            .color = color,
            .depth = depth,
            .resolve = resolve,
            .color_att = sg.makeView(.{ .color_attachment = .{ .image = color } }),
            .depth_att = sg.makeView(.{ .depth_stencil_attachment = .{ .image = depth } }),
            .resolve_att = if (resolve) |r| sg.makeView(.{ .resolve_attachment = .{ .image = r } }) else null,
            .tex = .{ .image = shown, .view = sg.makeView(.{ .texture = .{ .image = shown } }), .width = portrait_size, .height = portrait_size },
        };
    }
};

/// Camera position from a view matrix.
pub fn eyeOf(view: math.Mat4) math.Vec3 {
    const t: math.Vec3 = .{ view[12], view[13], view[14] };
    return .{
        -(view[0] * t[0] + view[1] * t[1] + view[2] * t[2]),
        -(view[4] * t[0] + view[5] * t[1] + view[6] * t[2]),
        -(view[8] * t[0] + view[9] * t[1] + view[10] * t[2]),
    };
}

/// Cutscene distance culling, GameObjectInstance::DistanceCull (0x4d5bb0)
/// and ComputeFadeOut (0x4d5a20): while a cineractive runs (View_Record
/// 2) an object farther from the camera than the culling distance is not
/// drawn (height counts a quarter), and it fades out over the last tenth
/// (cfgFADE_OUT_START_FRACTION 0.9). The distance is the script's
/// SetObjectCullingDistance or ART_CFG.h's; craft (ships, stations,
/// planets) wider than 200 get radius x distance x 0.01. 1 outside
/// cutscenes.
pub fn cutsceneFade(m: *const MapState, index: usize, eye: math.Vec3) f32 {
    const run = state.mission orelse return 1;
    const p = &run.game.presentation;
    if (!p.cineractive) return 1;
    const e = &m.world.entities.items[index];
    const pos = toRender(e.position);
    const dx = pos[0] - eye[0];
    const dy = (pos[1] - eye[1]) * 0.25;
    const dz = pos[2] - eye[2];
    const dist = @sqrt(dx * dx + dy * dy + dz * dz);
    var limit = p.culling_distance orelse state.culling_distance;
    if (e.object_type) |t| {
        const craft = t.kind == .ship or t.kind == .planet or sim.types.isStation(t.kind);
        if (craft and t.radius > 200) limit = t.radius * limit * 0.01;
    }
    if (dist >= limit) return 0;
    const start = 0.9 * limit;
    return if (dist > start) (limit - dist) / (limit - start) else 1;
}

/// Each billboard group's brightness before nebula occlusion: 0 where
/// the fog of war hides its object, faded by cutscene culling.
pub fn updateGroupFades(m: *MapState, view: math.Mat4) void {
    const eye = eyeOf(view);
    for (m.group_entity, 1..) |index, g| {
        m.nebula_fade[g] = if (shownToPlayer(m, index)) cutsceneFade(m, index, eye) else 0;
    }
}

/// A request to film something (ShotDirector::AddShot): `priority` falls
/// linearly to 0 over `duration` seconds, then the shot is dropped.
pub const CineShot = struct {
    subject: u32,
    target: u32 = 0,
    pos: math.Vec3,
    priority: f32,
    duration: f32,
    left: f32,

    pub fn value(self: CineShot) f32 {
        return if (self.duration > 0) self.left / self.duration * self.priority else self.priority;
    }
};

/// The cinematic panel's director, after the game's ShotDirector and
/// CinematicCamera: game events request shots; requests within
/// `scene_radius` of each other form a scene whose score is the sum of
/// their values. The camera keeps its shot until it runs out (or a scene
/// scores more than twice as much), then takes the best scene; with no
/// requests it films a random visible object for a while.
pub const Director = struct {
    const scene_radius = 600;
    /// Hold time of a shot of a random object (a guess).
    const idle_seconds = 8;

    shots: [64]CineShot = undefined,
    count: usize = 0,
    /// Entity ids filmed (0: nothing yet).
    subject: u32 = 0,
    target: u32 = 0,
    left: f32 = 0,
    heard_destroyed: usize = 0,
    /// Camera direction around the subject for shots without a target,
    /// fixed for the shot (the game's camera does not orbit).
    angle: f32 = 0,
    /// Camera, smoothed within a shot; null cuts to the new framing.
    eye: ?math.Vec3 = null,
    look: math.Vec3 = .{ 0, 0, 0 },
    rng: std.Random.DefaultPrng = .init(0x5eed),

    pub fn add(self: *Director, m: *const MapState, subject: u32, target: u32, priority: f32, duration: f32) void {
        if (subject == 0 or subject > m.world.entities.items.len) return;
        const e = &m.world.entities.items[subject - 1];
        // Only what the player may see.
        if (!playerSees(m, e)) return;
        const shot: CineShot = .{ .subject = subject, .target = target, .pos = entityPosition(m, subject - 1), .priority = priority, .duration = duration, .left = duration };
        if (self.count < self.shots.len) {
            self.shots[self.count] = shot;
            self.count += 1;
            return;
        }
        var low: usize = 0;
        for (self.shots, 0..) |s, i| if (s.value() < self.shots[low].value()) {
            low = i;
        };
        if (self.shots[low].value() < shot.value()) self.shots[low] = shot;
    }

    /// Sum of shot values within the scene radius of `pos`.
    pub fn sceneScore(self: *const Director, pos: math.Vec3) f32 {
        var sum: f32 = 0;
        for (self.shots[0..self.count]) |s| if (vecDistance(s.pos, pos) < scene_radius) {
            sum += s.value();
        };
        return sum;
    }

    /// The best scene's most valuable shot, with the scene's score.
    pub fn best(self: *const Director) ?struct { shot: CineShot, score: f32 } {
        var top: ?usize = null;
        var top_score: f32 = 0;
        for (self.shots[0..self.count], 0..) |s, i| {
            const sc = self.sceneScore(s.pos);
            if (top == null or sc > top_score) {
                top = i;
                top_score = sc;
            }
        }
        const t = top orelse return null;
        var pick = self.shots[t];
        for (self.shots[0..self.count]) |s| if (vecDistance(s.pos, self.shots[t].pos) < scene_radius and s.value() > pick.value()) {
            pick = s;
        };
        return .{ .shot = pick, .score = top_score };
    }

    pub fn update(self: *Director, m: *const MapState, dt: f32) void {
        var i: usize = 0;
        while (i < self.count) {
            self.shots[i].left -= dt;
            if (self.shots[i].left <= 0) {
                self.count -= 1;
                self.shots[i] = self.shots[self.count];
            } else i += 1;
        }
        self.left -= dt;
        const alive = self.subject != 0 and self.subject <= m.world.entities.items.len and m.world.entities.items[self.subject - 1].alive;
        const current = if (alive) self.sceneScore(entityPosition(m, self.subject - 1)) else 0;
        if (self.best()) |b| if (!alive or self.left <= 0 or b.score > current * 2) {
            if (b.shot.subject != self.subject) self.eye = null;
            self.subject = b.shot.subject;
            self.target = b.shot.target;
            self.left = b.shot.left;
            return;
        };
        if (alive and self.left > 0) return;
        // Nothing requested: a random object the player can see.
        const n = m.placed.items.len;
        if (n == 0) return;
        var tries: usize = 0;
        while (tries < 100) : (tries += 1) {
            const p = &m.placed.items[self.rng.random().uintLessThan(usize, n)];
            const e = &m.world.entities.items[p.entity];
            const t = e.object_type orelse continue;
            if (!e.alive or (t.kind != .ship and !sim.types.isStation(t.kind))) continue;
            if (!playerSees(m, e)) continue;
            if (e.id != self.subject) self.eye = null;
            self.subject = e.id;
            self.target = 0;
            self.left = idle_seconds;
            return;
        }
    }
};

pub fn vecDistance(a: math.Vec3, b: math.Vec3) f32 {
    const d = math.sub(a, b);
    return @sqrt(math.dot(d, d));
}

/// Shot requests from the last simulation step, with the game's
/// priorities and durations where known (AddShot call sites: explosions
/// 14, construction rig start 4/5 s and finish 4/3 s, shipyard 3 s; weapon
/// fire's values are computed at run time, 1/2 s is a guess).
pub fn feedDirector(m: *MapState) void {
    const d = &state.director;
    for (m.world.fired.items) |f| {
        const e = &m.world.entities.items[f.shooter - 1];
        d.add(m, f.shooter, e.attack orelse 0, 1, 2);
    }
    // Hits on a dying craft: its sequence 0.5 s shorter each
    // (Craft::DestroyShip).
    for (m.world.dying_hits.items) |id| {
        for (state.deaths.items) |*dd| if (dd.entity == id - 1 and dd.exploded == null) {
            dd.duration -= 0.5;
        };
    }
    // Wormhole transits (the game's wormhole routines use priority 6).
    for (m.world.transits.items) |tr| {
        d.add(m, tr.entry, tr.ship, 6, 3);
        d.add(m, tr.exit, tr.ship, 6, 3);
    }
    for (m.world.building.items) |b| switch (b.kind) {
        .started => d.add(m, b.object, b.builder, 4, 5),
        .finished => d.add(m, b.object, b.builder, 4, 3),
        .produced => d.add(m, b.object, b.builder, 3, 3),
        .embryo_begin, .embryo_cancel => {},
    };
    while (d.heard_destroyed < m.world.destroyed.items.len) : (d.heard_destroyed += 1) {
        d.add(m, m.world.destroyed.items[d.heard_destroyed], 0, 14, 3);
    }
}

/// Moves the cinematic camera to the director's shot and renders the world
/// through it into the portrait target (its own pass, before the main one).
pub fn updatePortrait(m: *MapState, dt: f32) void {
    if (state.hud == null) return;
    const d = &state.director;
    d.update(m, dt);
    const p = placedOf(m, d.subject) orelse return;
    if (state.portrait == null) state.portrait = Portrait.init();
    const pt = &state.portrait.?;

    // Framing: with a target, over the subject's shoulder towards it;
    // otherwise a fixed three-quarter view chosen when the shot starts.
    const up: math.Vec3 = .{ 0, 1, 0 };
    const s = placedPosition(p);
    const r = modelRadius(p);
    var eye: math.Vec3 = undefined;
    var look: math.Vec3 = undefined;
    const tp = placedOf(m, d.target);
    if (tp != null and m.world.entities.items[tp.?.entity].alive and vecDistance(placedPosition(tp.?), s) > 1) {
        const t = placedPosition(tp.?);
        const back = math.normalize(math.sub(s, t));
        const side = math.normalize(math.cross(back, up));
        eye = math.add(s, math.add(math.scale(back, r * 2.2), math.add(math.scale(up, r * 0.9), math.scale(side, r * 1.2))));
        look = math.add(s, math.scale(math.sub(t, s), 0.35));
    } else {
        if (d.eye == null) d.angle = m.world.entities.items[p.entity].heading + 0.8;
        eye = math.add(s, .{ @sin(d.angle) * r * 2.8, r * 0.9, @cos(d.angle) * r * 2.8 });
        look = s;
    }
    if (d.eye) |prev| {
        const k = 1 - @exp(-dt * 3);
        eye = math.add(prev, math.scale(math.sub(eye, prev), k));
        look = math.add(d.look, math.scale(math.sub(look, d.look), k));
    }
    d.eye = eye;
    d.look = look;

    var action: sg.PassAction = .{};
    action.colors[0] = .{ .load_action = .CLEAR, .clear_value = .{ .r = 0.01, .g = 0.012, .b = 0.03, .a = 1 } };
    var att: sg.Attachments = .{};
    att.colors[0] = pt.color_att;
    if (pt.resolve_att) |ra| att.resolves[0] = ra;
    att.depth_stencil = pt.depth_att;
    sg.beginPass(.{ .action = action, .attachments = att, .label = "portrait" });
    defer sg.endPass();
    const view = math.lookAt(eye, look, up);
    const fov = std.math.degreesToRadians(45);
    const proj = state.renderer.projection(fov, 1, @max(r * 0.05, 2), 80_000);
    drawWorld(m, view, math.mul(proj, view), state.renderer.projection(fov, 1, 10, 100_000), false);
}

pub fn drawPortraitPanel(hd: *render.hud.Hud, u: *const render.ui.Ui) void {
    const panel = hd.rect("cinematicPanelArea") orelse return;
    const disp = hd.rect("cinematicDisplayArea") orelse render.ui.Rect{ .x = 25, .y = 19, .w = 320, .h = 320 };
    const dst = offset(panel, disp);
    const white = [4]f32{ 1, 1, 1, 1 };
    if (state.cine_movie) |*mv| {
        // CinematicView::Render: the movie on black (BlitToBlackBackground),
        // scaled to fit the display area.
        mv.upload();
        u.draw(&hd.white, dst, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .{ 0, 0, 0, 1 });
        const mw = mv.texture.width;
        const mh = mv.texture.height;
        const k = @min(dst.w / mw, dst.h / mh);
        const r: render.ui.Rect = .{ .x = dst.x + (dst.w - mw * k) / 2, .y = dst.y + (dst.h - mh * k) / 2, .w = mw * k, .h = mh * k };
        u.draw(&mv.texture, r, .{ .x = 0, .y = 0, .w = mw, .h = mh }, white);
    } else if (placedOf(state_map(), state.director.subject) != null and state.portrait != null) {
        const size: f32 = portrait_size;
        // GL render targets are stored bottom-up.
        const flip = switch (sg.queryBackend()) {
            .GLCORE, .GLES3 => true,
            else => false,
        };
        const src: render.ui.Rect = if (flip) .{ .x = 0, .y = size, .w = size, .h = -size } else .{ .x = 0, .y = 0, .w = size, .h = size };
        // Opaque: the render target's alpha is whatever the ship's
        // materials wrote (texture alpha, additive glows), so blending it
        // let the scene behind the panel show through the ship.
        u.drawSolid(&state.portrait.?.tex, dst, src, white);
    } else _ = hd.drawSprite(u, spriteKey(hd, "cinematicDefaultBackground", "cinematic_background"), dst, white);
    hd.drawPanel(u, "cinematicPanelArea", "cinematicBackgroundPanel");
    const p0 = u.toWindow(panel.x, panel.y);
    addButton(.{ .x = p0[0], .y = p0[1], .w = panel.w * u.scale, .h = panel.h * u.scale, .action = .panel });
}

/// Texts, fade, objectives, sounds and the outcome of the
/// running mission.
/// Follows the script's cinematic movie: opens it when one starts, plays
/// it (with its sound; game sounds pause, AudioManager::PauseAudio) and
/// closes it when the script's timer ends it.
pub fn updateCineMovie(p: *const armada.script.game.Presentation, dt: f32) void {
    const want = p.movie;
    const same = if (want) |n| if (state.cine_movie_name) |o| n.ptr == o.ptr and n.len == o.len else false else state.cine_movie_name == null;
    if (!same) {
        closeCineMovie();
        if (want) |name| {
            state.cine_movie_name = name;
            state.cine_movie = openCineMovie(name);
            if (state.cine_movie) |*mv| if (state.audio) |*a| {
                mv.playSound(state.bink_tables.?, a) catch {};
            };
        }
    }
    if (state.audio) |*a| a.paused = state.cine_movie_name != null;
    if (state.cine_movie) |*mv| mv.advance(dt, false);
}

pub fn openCineMovie(name: []const u8) ?render.movie.Movie {
    const tables = binkTables() orelse return null;
    var dir = armada.files.openDir(state.io, state.install.dir, "animations") catch return null;
    defer dir.close(state.io);
    const bytes = armada.files.read(state.io, dir, state.gpa, name, .limited(256 << 20)) catch {
        std.debug.print("mapview: no bink named {s}\n", .{name});
        return null;
    };
    return render.movie.Movie.open(state.gpa, tables, bytes, "cine-movie") catch |err| {
        std.debug.print("mapview: cannot play {s} ({t})\n", .{ name, err });
        state.gpa.free(bytes);
        return null;
    };
}

pub fn binkTables() ?*const armada.bink_tables.Tables {
    if (state.bink_tables) |t| return t;
    if (state.bink_tables_tried) return null;
    state.bink_tables_tried = true;
    const dll = state.install.dir.readFileAlloc(state.io, "binkw32.dll", state.gpa, .limited(4 << 20)) catch |err| {
        std.debug.print("mapview: no binkw32.dll ({t}); movies off\n", .{err});
        return null;
    };
    defer state.gpa.free(dll);
    const tables = state.gpa.create(armada.bink_tables.Tables) catch return null;
    var arena = std.heap.ArenaAllocator.init(state.gpa);
    defer arena.deinit();
    tables.* = armada.bink_tables.load(arena.allocator(), dll) catch |err| {
        std.debug.print("mapview: binkw32.dll not usable ({t}); movies off\n", .{err});
        state.gpa.destroy(tables);
        return null;
    };
    state.bink_tables = tables;
    return tables;
}

pub fn closeCineMovie() void {
    if (state.cine_movie) |*mv| mv.deinit();
    state.cine_movie = null;
    state.cine_movie_name = null;
    if (state.audio) |*a| a.paused = false;
}
