//! The camera: overview and tactical views, camera keys, the mission script's camera.

const std = @import("std");
const sokol = @import("sokol");
const sapp = sokol.app;
const armada = @import("armada");
const render = @import("render");
const math = armada.math;
const state = &@import("state.zig").state;
const link = &@import("link.zig").link;
const MapState = @import("state.zig").MapState;
const MissionRun = @import("state.zig").MissionRun;
const entityPosition = @import("models.zig").entityPosition;
const homeOf = @import("setup.zig").homeOf;
const smoothPosition = @import("models.zig").smoothPosition;
const toRender = @import("frame.zig").toRender;

pub const Overview = struct {
    enabled: bool = false,
    focus: f32 = 200,
    height: f32 = 1000,
    init_height: f32 = 1000,
    min_height: f32 = 10,
    max_height: f32 = 2200,
    /// Scrolling (cOverViewImp::mCheckCameraPan, ParabolicCamera::Pan):
    /// screen-edge band in pixels, the pan scale, acceleration and the
    /// speed limits, and the keyboard rate (RTS_CFG.h).
    border: f32 = 2,
    coefficient: f32 = 90000,
    acceleration: f32 = 3,
    max_speed: f32 = 2,
    initial_speed: f32 = 1,
    keyboard_rate: f32 = 2,
    /// Right-drag scrolling (FASTSCROLL_COEFFICIENT).
    fast: f32 = 0.005,
    /// Scroll speed now: starts at `initial_speed`, grows by 1 a second
    /// while scrolling, at most `max_speed`.
    speed: f32 = 1,
    /// Fixed heading (OVERVIEW_INIT_ROTATION): the game's overhead camera
    /// never turns in play (only its constructor, reset and loading set
    /// it).
    rotation: f32 = 0,
    /// The grid render mode per view, [overhead, tactical]
    /// (GridRenderState, cfgSTRATEGIC_GRID_RENDER and
    /// cfgTACTICAL_GRID_RENDER): 0 the grid, 1 the grid and a height post
    /// under every object, 2 nothing. grid_toggle (Alt+G) steps 0, 1, 2.
    grid_mode: [2]u8 = .{ 0, 2 },
    /// TacticalCamera::Scroll's turn rate (CINEMATIC_ROTATION_COEFFECIENT).
    rotation_coefficient: f32 = 0.035,

    pub fn fromConfig(c: *const armada.cfg.Config) Overview {
        var o: Overview = .{};
        if (c.getInt("cfgSTRATEGIC_GRID_RENDER")) |v| o.grid_mode[0] = @intCast(std.math.clamp(v, 0, 2));
        if (c.getInt("cfgTACTICAL_GRID_RENDER")) |v| o.grid_mode[1] = @intCast(std.math.clamp(v, 0, 2));
        if (c.getFloat("CINEMATIC_ROTATION_COEFFECIENT")) |v| o.rotation_coefficient = @floatCast(v);
        if (c.getFloat("OVERVIEW_PARABOLA_FOCUS")) |v| o.focus = @floatCast(v);
        if (c.getFloat("OVERVIEW_INIT_HEIGHT")) |v| o.init_height = @floatCast(v);
        if (c.getFloat("OVERVIEW_MIN_HEIGHT")) |v| o.min_height = @floatCast(v);
        if (c.getFloat("OVERVIEW_MAX_HEIGHT")) |v| o.max_height = @floatCast(v);
        if (c.getFloat("OVERVIEW_INIT_ROTATION")) |v| o.rotation = @floatCast(v);
        if (c.getFloat("SCROLL_BORDER_WIDTH")) |v| o.border = @floatCast(v);
        if (c.getFloat("SCROLL_COEFFICIENT")) |v| o.coefficient = @floatCast(v);
        if (c.getFloat("SCROLL_ACCELERATION")) |v| o.acceleration = @floatCast(v);
        if (c.getFloat("MAX_SCROLL_SPEED")) |v| o.max_speed = @floatCast(v);
        if (c.getFloat("INITIAL_SCROLL_SPEED")) |v| o.initial_speed = @floatCast(v);
        if (c.getFloat("KEYBOARD_SCROLL_RATE")) |v| o.keyboard_rate = @floatCast(v);
        if (c.getFloat("FASTSCROLL_COEFFICIENT")) |v| o.fast = @floatCast(v);
        o.speed = o.initial_speed;
        o.height = o.init_height;
        return o;
    }

    /// One wheel notch: the game's ParabolicCamera::Zoom multiplies the
    /// height by 1 + amount, a notch (120) being -0.12.
    pub fn zoom(self: *Overview, notches: f32) void {
        self.height = std.math.clamp(self.height * (1 - 0.12 * notches), self.min_height, self.max_height);
    }
};

/// Scrolls the overhead camera: the mouse in the screen-edge band (deeper
/// in, faster) or the arrow keys (keyboard rate x 0.5). The direction is
/// scaled by acceleration x speed x frame time and by the game's pan scale
/// coefficient / (|start height - height| + start height), and moves the
/// look-at point along the camera's right and forward axes on the map.
pub fn scrollOverview(dt: f32) void {
    const o = &state.overview;
    if (!o.enabled) return;
    if (state.mission) |run| if (run.game.presentation.cineractive) return;
    if (state.map == null) return;
    var dx: f32 = 0;
    var dy: f32 = 0;
    if (state.mouse_in and o.border > 0) {
        const w = sapp.widthf();
        const h = sapp.heightf();
        const x = state.mouse[0];
        const y = state.mouse[1];
        if (x < o.border) dx = -(o.border - x) / o.border else if (x > w - 1 - o.border) dx = (x - (w - 1 - o.border)) / o.border;
        if (y < o.border) dy = (o.border - y) / o.border else if (y > h - 1 - o.border) dy = -(y - (h - 1 - o.border)) / o.border;
        // The mouse scroll speed setting (profile +0x08, cOverViewImp::
        // mCheckCameraPan).
        const rate = link.settings.mouseScrollRate();
        dx *= rate;
        dy *= rate;
    }
    // The keyboard scroll speed setting is the profile's keyboard rate
    // (+0x0c, RTS_CFG.h KEYBOARD_SCROLL_RATE by default); in the viewer,
    // the config's.
    const kb_rate = if (link.embedded) link.settings.keyboardScrollRate() else o.keyboard_rate;
    const k = kb_rate * 0.5;
    if (state.scroll_keys.left) dx -= k;
    if (state.scroll_keys.right) dx += k;
    if (state.scroll_keys.up) dy += k;
    if (state.scroll_keys.down) dy -= k;
    if (dx == 0 and dy == 0) {
        o.speed = o.initial_speed;
        return;
    }
    o.speed = @min(o.speed, o.max_speed);
    const step = o.acceleration * o.speed * dt;
    o.speed += dt;
    panOverview(dx * step, dy * step);
}

/// ParabolicCamera::Pan: moves the look-at point by `right` and `forward`
/// times coefficient / (|start height - height| + start height), along the
/// camera's axes, within the map.
pub fn panOverview(right_amount: f32, forward_amount: f32) void {
    const o = &state.overview;
    const m = &(state.map orelse return);
    const scale = o.coefficient / (@abs(o.init_height - o.height) + o.init_height);
    const dx = right_amount * scale;
    const dy = forward_amount * scale;
    const step: f32 = 1;
    var fwd = math.sub(state.camera.target, state.camera.eye());
    fwd[1] = 0;
    if (math.dot(fwd, fwd) < 1e-6) return;
    fwd = math.normalize(fwd);
    const right = math.normalize(math.cross(fwd, .{ 0, 1, 0 }));
    const t = math.add(state.camera.target, math.add(math.scale(right, dx * step), math.scale(fwd, dy * step)));
    // Stay over the map.
    state.camera.target = clampToMap(m, t);
}

/// `p` (render space) moved inside the map's bounds on the ground plane.
pub fn clampToMap(m: *const MapState, p: math.Vec3) math.Vec3 {
    var t = p;
    if (m.world.bounds) |b| {
        t[0] = std.math.clamp(t[0], b[0][0], @max(b[0][0], b[1][0]));
        t[2] = std.math.clamp(t[2], -@max(b[0][2], b[1][2]), -b[0][2]);
    } else {
        t[0] = std.math.clamp(t[0], m.center[0] - m.radius, m.center[0] + m.radius);
        t[2] = std.math.clamp(t[2], m.center[2] - m.radius, m.center[2] + m.radius);
    }
    return t;
}

pub const camera_actions = [_][]const u8{ "zoom_factor_minus", "zoom_factor_plus", "camera_rotate_minus", "camera_rotate_plus" };

/// A key bound (Input.map) to a held camera action starts holding it.
pub fn holdCameraKey(key: sapp.Keycode, modifiers: u32) bool {
    for (state.hotkeys) |h| {
        if (!h.matches(key, modifiers)) continue;
        for (camera_actions, 0..) |a, i| if (std.mem.eql(u8, h.action, a)) {
            state.camera_keys[i] = key;
            return true;
        };
    }
    return false;
}

/// The held camera keys, each frame (not in cutscenes):
/// - Zoom (mCheckCameraZoom): zoom_factor_minus out, zoom_factor_plus
///   in, at 0.5 a second into Zoom: the overhead camera's height times
///   (1 + amount) (ParabolicCamera::Zoom), the tactical camera's zoom
///   times e^(1.5 x amount) (TacticalCamera::Zoom).
/// - Turning (mCheckCameraPan): only in the tactical view
///   (View_Record 1), with Ctrl held, camera_rotate_plus/minus add
///   +-0.15 x the keyboard scroll rate to the sideways scroll, which
///   TacticalCamera::Scroll turns into a turn about the target (x 25 x
///   the frame time x CINEMATIC_ROTATION_COEFFECIENT). The overhead
///   camera ignores them (its heading never changes in play).
pub fn cameraKeys(dt: f32) void {
    const o = &state.overview;
    if (!o.enabled) return;
    if (state.mission) |run| if (run.game.presentation.cineractive) return;
    var zoom: f32 = 0;
    if (state.camera_keys[0] != .INVALID) zoom = 1;
    if (state.camera_keys[1] != .INVALID) zoom -= 1;
    if (zoom != 0) {
        const amount = 0.5 * zoom * dt;
        if (state.tactical) {
            state.camera.distance = std.math.clamp(state.camera.distance * @exp(1.5 * amount), 100, 2000);
        } else o.height = std.math.clamp(o.height * (1 + amount), o.min_height, o.max_height);
    }
    if (!state.tactical) return;
    const kb_rate = if (link.embedded) link.settings.keyboardScrollRate() else o.keyboard_rate;
    var turn: f32 = 0;
    if (state.camera_keys[3] != .INVALID) turn += 0.15 * kb_rate;
    if (state.camera_keys[2] != .INVALID) turn -= 0.15 * kb_rate;
    state.camera.yaw += turn * dt * 25 * o.rotation_coefficient;
}

/// center_player (cOverViewImp 0x5248b3): the camera to the player's
/// start, the map's Camera_<team> path.
pub fn centerPlayer(m: *const MapState) void {
    var buf: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "Camera_{d}", .{1}) catch return;
    for (m.bzn_paths) |p| if (std.ascii.eqlIgnoreCase(p.name, name) and p.points.len > 0) {
        state.camera.target = toRender(p.points[0]);
        return;
    };
}

/// The overhead camera's distance and pitch from its height (not while a
/// cutscene drives the camera).
pub fn applyOverview() void {
    const o = &state.overview;
    if (!o.enabled or state.tactical) return;
    if (state.mission) |run| if (run.game.presentation.cineractive) return;
    const d = @sqrt(o.focus * o.height);
    state.camera.yaw = o.rotation;
    state.camera.distance = @sqrt(d * d + o.height * o.height);
    state.camera.pitch = std.math.atan2(o.height, d);
}

pub const fovy: f32 = std.math.degreesToRadians(45);

pub fn viewProjection(w: f32, h: f32) math.Mat4 {
    const radius = if (state.map) |m| m.radius else 5000;
    const near = @max(state.camera.distance * 0.01, 1);
    var far = state.camera.distance + radius * 4;
    // A cutscene's far plane (SetClippingDistance).
    if (state.mission) |run| if (run.game.presentation.cineractive) if (run.game.presentation.far_clip) |c| {
        far = @max(@min(far, c), near * 2);
    };
    const proj = state.renderer.projection(fovy, w / @max(h, 1), near, far);
    return math.mul(proj, state.camera.view());
}

pub fn resetCamera() void {
    const m = state.map orelse return;
    state.camera.target = m.center;
    state.camera.distance = m.radius * 2.2;
    state.overview.enabled = false;
    state.camera.yaw = 0;
    state.camera.pitch = 1.0;
    state.camera.min_distance = 20;
    // A game (skirmish or campaign mission): the game's overhead camera,
    // over the start, else over the player's first unit.
    if (m.start != null or state.mission_stem != null) {
        if (m.start) |p| {
            state.camera.target = toRender(p);
        } else if (homeOf(&m)) |i| state.camera.target = entityPosition(&m, i);
        state.overview.enabled = true;
        state.overview.height = state.overview.init_height;
        // The viewer's debug overlays (map paths, object markers) are not
        // part of the game's view: off in games (P and K bring them back).
        state.show_paths = false;
        state.show_markers = false;
        applyOverview();
    }
}

pub const SavedCamera = struct { camera: render.OrbitCamera, overview: Overview };

/// Cutscene camera: the eye on the shot's path (walked at its speed) or
/// on its object (plus the camera offset), looking at the target.
pub fn updateMissionCamera(run: *MissionRun, dt: f32) void {
    const p = &run.game.presentation;
    if (p.cineractive and run.saved_camera == null) {
        run.saved_camera = .{ .camera = state.camera, .overview = state.overview };
    } else if (!p.cineractive) if (run.saved_camera) |s| {
        state.camera = s.camera;
        state.overview = s.overview;
        run.saved_camera = null;
        applyOverview();
    };
    if (p.center_on) |c| {
        state.camera.target = toRender(c);
        p.center_on = null;
    }
    const shot = p.shot orelse return;
    if (!p.cineractive) return;
    if (shot.serial != run.shot_serial) {
        run.shot_serial = shot.serial;
        run.shot_time = 0;
    }
    if (!state.paused) run.shot_time += dt;
    const eye = anchorPosition(run, shot.eye, shot.speed, run.shot_time) orelse return;
    const look = if (shot.target) |t| anchorPosition(run, t, 0, 0) else anchorPosition(run, shot.eye, shot.speed, run.shot_time + 1);
    const off = if (p.camera_offset_relative) relativeOffset(run, shot.eye, shot.speed, run.shot_time, eye, p.camera_offset) else p.camera_offset;
    const e = toRender(.{ eye[0] + off[0], eye[1] + off[1], eye[2] + off[2] });
    const t = toRender(look orelse return);
    const d = math.sub(e, t);
    const dist = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
    if (dist < 1) return;
    state.camera.target = t;
    state.camera.distance = dist;
    state.camera.pitch = std.math.asin(std.math.clamp(d[1] / dist, -1, 1));
    state.camera.yaw = std.math.atan2(d[0], d[2]);
}

/// A camera offset given in the eye's own frame, in world (game) axes:
/// x along its right, y up, z along its front. The game builds the frame
/// from the anchor's direction (BuildDirectionalMatrix): an object's
/// heading, a path's direction of travel.
pub fn relativeOffset(run: *MissionRun, a: armada.script.game.Anchor, speed: f32, time: f32, at: [3]f32, off: [3]f32) [3]f32 {
    var front: [3]f32 = .{ 0, 0, 1 };
    switch (a) {
        .object => |h| if (run.game.entity(h)) |e| {
            front = .{ @sin(e.heading), 0, @cos(e.heading) };
        },
        .path => if (anchorPosition(run, a, speed, time + 0.1)) |next| {
            const d: [3]f32 = .{ next[0] - at[0], 0, next[2] - at[2] };
            const len = @sqrt(d[0] * d[0] + d[2] * d[2]);
            if (len > 1e-4) front = .{ d[0] / len, 0, d[2] / len };
        },
        .point => {},
    }
    // Storm3D is left-handed: right = up x front.
    const right: [3]f32 = .{ front[2], 0, -front[0] };
    return .{
        off[0] * right[0] + off[2] * front[0],
        off[1],
        off[0] * right[2] + off[2] * front[2],
    };
}

pub fn anchorPosition(run: *MissionRun, a: armada.script.game.Anchor, speed: f32, time: f32) ?[3]f32 {
    switch (a) {
        .point => |pt| return pt,
        // Interpolated like the ship's model, so a camera following it
        // moves smoothly instead of jumping at each simulation tick.
        .object => |h| return smoothPosition(run.game.entity(h) orelse return null),
        .path => |path| {
            // `speed` is path segments a second (see Presentation.pathT;
            // CineractiveConstantSpeed evens it out by segment length).
            const pts = path.points;
            if (pts.len == 0) return null;
            const t = run.game.presentation.pathT(pts.len, speed, time);
            const last: f32 = @floatFromInt(pts.len - 1);
            if (t >= last) return pts[pts.len - 1];
            const i: usize = @intFromFloat(@floor(t));
            const f = t - @floor(t);
            const a0 = pts[i];
            const b = pts[i + 1];
            return .{ a0[0] + (b[0] - a0[0]) * f, a0[1] + (b[1] - a0[1]) * f, a0[2] + (b[2] - a0[2]) * f };
        },
    }
}
