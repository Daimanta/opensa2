//! The minimap.

const std = @import("std");
const sokol = @import("sokol");
const sg = sokol.gfx;
const sapp = sokol.app;
const armada = @import("armada");
const render = @import("render");
const math = armada.math;
const sim = armada.sim;
const state = &@import("state.zig").state;
const HudButton = @import("state.zig").HudButton;
const MapState = @import("state.zig").MapState;
const MessageMark = @import("sound.zig").MessageMark;
const addButton = @import("hud.zig").addButton;
const buttonTint = @import("tooltips.zig").buttonTint;
const groundPointAt = @import("input.zig").groundPointAt;
const hoverTime = @import("tooltips.zig").hoverTime;
const modelRadius = @import("models.zig").modelRadius;
const offset = @import("hud.zig").offset;
const orderMoveTo = @import("input.zig").orderMoveTo;
const ownMovers = @import("select.zig").ownMovers;
const showTooltip = @import("tooltips.zig").showTooltip;
const spriteKey = @import("hud.zig").spriteKey;
const toRender = @import("frame.zig").toRender;
const clampToMap = @import("camera.zig").clampToMap;
const uiString = @import("tooltips.zig").uiString;
const voice = @import("sound.zig").voice;

/// Texels per side of the minimap's fog grid (the game's radar texture).
pub const minimap_res = 128;

/// How strongly the fog covers what was seen before: the "fog" material's
/// 0.3 is its transparency (ST3D_Material, 0x6445c0, keeps 1 - 0.3).
const fog_alpha: u8 = 179;

/// The minimap (the game's RadarComponent/MapRadar): a 128x128 grid over
/// the map square, refreshed every half second, where cells the player's
/// (and allies') scanners cover are clear, cells seen before are fogged and
/// the rest shrouded; objects as dots in team colours on top; filters for
/// ships and stations (all, allied, enemy, neutral).
pub const Minimap = struct {
    explored: [minimap_res * minimap_res]bool = @splat(false),
    visible: [minimap_res * minimap_res]bool = @splat(false),
    /// The fog layer as RGBA, written to `tex` each frame (transient).
    pixels: [minimap_res * minimap_res * 4]u8 = @splat(0),
    timer: f32 = 0,
    ship_filter: u2 = 0,
    station_filter: u2 = 0,
    image: ?sg.Image = null,
    tex: ?render.ui.Texture = null,
    /// The HUD's fog and shroud sprites (minimapFogSprite "map_fog",
    /// minimapShroudSprite "map_shroud"), resampled to the grid as RGBA.
    fog_texels: ?[]u8 = null,
    shroud_texels: ?[]u8 = null,
    /// The cached map (RadarComponent::CacheMap 0x4e9e40): no-warp zones
    /// and map sprites (nebulae, asteroid fields), drawn additively under
    /// the objects, fog and shroud.
    map_pixels: [minimap_res * minimap_res * 4]u8 = @splat(0),
    map_image: ?sg.Image = null,
    map_tex: ?render.ui.Texture = null,
    /// Map sprites' texels by lower-case sprite name (null: not loadable).
    map_sprites: std.StringHashMapUnmanaged(?[]u8) = .empty,

    /// Frees the sprite layers and the texture; the next update rebuilds
    /// them (the shell runs mapview once per mission).
    pub fn deinit(self: *Minimap) void {
        if (self.fog_texels) |t| state.gpa.free(t);
        if (self.shroud_texels) |t| state.gpa.free(t);
        if (self.tex) |t| sg.destroyView(t.view);
        if (self.image) |img| sg.destroyImage(img);
        if (self.map_tex) |t| sg.destroyView(t.view);
        if (self.map_image) |img| sg.destroyImage(img);
        var it = self.map_sprites.iterator();
        while (it.next()) |kv| {
            state.gpa.free(kv.key_ptr.*);
            if (kv.value_ptr.*) |t| state.gpa.free(t);
        }
        self.map_sprites.deinit(state.gpa);
        self.* = .{};
    }

    pub fn reset(self: *Minimap) void {
        self.explored = @splat(false);
        self.visible = @splat(false);
        self.timer = 0;
    }

    /// `explore`: cells in sight now also become explored.
    pub fn update(self: *Minimap, m: *const MapState, dt: f32, explore: bool) void {
        if (self.image == null) {
            const img = sg.makeImage(.{ .usage = .{ .write_transient = true }, .width = minimap_res, .height = minimap_res, .pixel_format = .RGBA8, .label = "minimap-fog" });
            self.image = img;
            self.tex = .{ .image = img, .view = sg.makeView(.{ .texture = .{ .image = img } }), .width = minimap_res, .height = minimap_res };
        }
        if (self.map_image == null) {
            const img = sg.makeImage(.{ .usage = .{ .write_transient = true }, .width = minimap_res, .height = minimap_res, .pixel_format = .RGBA8, .label = "minimap-map" });
            self.map_image = img;
            self.map_tex = .{ .image = img, .view = sg.makeView(.{ .texture = .{ .image = img } }), .width = minimap_res, .height = minimap_res };
        }
        if (self.fog_texels == null) if (state.hud) |*hd| {
            self.fog_texels = layerTexels(hd, spriteKey(hd, "minimapFogSprite", "map_fog"));
            self.shroud_texels = layerTexels(hd, spriteKey(hd, "minimapShroudSprite", "map_shroud"));
            self.timer = 0;
        };
        self.timer -= dt;
        if (self.timer <= 0) {
            self.timer = 0.5;
            // Without the shroud (instant action setting) the whole map
            // is explored from the start.
            if (state.skirmish) |sk| if (!sk.shroud) {
                self.explored = @splat(true);
            };
            self.scan(m, explore);
            self.cacheMap(m);
        }
        // Transient images must be written every frame they are used.
        sg.writeImageTransient(.{
            .src = .{ .data = sg.asRange(&self.pixels) },
            .dst = .{ .image = self.image.? },
            .size = .{ .width = minimap_res, .height = minimap_res, .num_slices = 1 },
        });
        sg.writeImageTransient(.{
            .src = .{ .data = sg.asRange(&self.map_pixels) },
            .dst = .{ .image = self.map_image.? },
            .size = .{ .width = minimap_res, .height = minimap_res, .num_slices = 1 },
        });
    }

    /// Rebuilds the cached map layer (RadarComponent::CacheMap): first
    /// each no-warp zone as a filled purple disc (ST3D_Colour_Purple),
    /// then each object's map sprite as a soft patch of `mapSize` texels
    /// (UpdateMapObject 0x4e9b40, ComputeDot 0x4e99d0, BlendPixels_*):
    /// the sprite's 128x128 texture is sampled at the same texel as the
    /// map, scaled by 1.5 - 2(dx²/w² + dy²/h²) clamped to 0..1 and OR'd in.
    pub fn cacheMap(self: *Minimap, m: *const MapState) void {
        self.map_pixels = @splat(0);
        const res: f32 = minimap_res;
        const span = m.radius * 2;
        const purple = [3]u8{ 80, 0, 48 };
        for (m.world.entities.items) |*e| {
            if (!e.alive) continue;
            const t = e.object_type orelse continue;
            const r = warpSuppressionRadius(t);
            if (r <= 0) continue;
            const p = toRender(e.position);
            const cx = (p[0] - (m.center[0] - m.radius)) / span * res;
            const cy = (p[2] - (m.center[2] - m.radius)) / span * res;
            const cr = r / span * res;
            const x0: i32 = @intFromFloat(@max(@floor(cx - cr), 0));
            const x1: i32 = @intFromFloat(@min(@ceil(cx + cr), res - 1));
            const y0: i32 = @intFromFloat(@max(@floor(cy - cr), 0));
            const y1: i32 = @intFromFloat(@min(@ceil(cy + cr), res - 1));
            var y = y0;
            while (y <= y1) : (y += 1) {
                var x = x0;
                while (x <= x1) : (x += 1) {
                    const dx = @as(f32, @floatFromInt(x)) + 0.5 - cx;
                    const dy = @as(f32, @floatFromInt(y)) + 0.5 - cy;
                    if (dx * dx + dy * dy > cr * cr) continue;
                    const px = self.map_pixels[@intCast((y * minimap_res + x) * 4)..][0..4];
                    px.* = .{ purple[0], purple[1], purple[2], 255 };
                }
            }
        }
        for (m.world.entities.items) |*e| {
            if (!e.alive) continue;
            const t = e.object_type orelse continue;
            if (t.map_sprite.len == 0) continue;
            const src = self.mapSprite(t.map_sprite) orelse continue;
            const p = toRender(e.position);
            const fx = (p[0] - (m.center[0] - m.radius)) / span;
            const fy = (p[2] - (m.center[2] - m.radius)) / span;
            if (fx < 0 or fx > 1 or fy < 0 or fy > 1) continue;
            const cx: i32 = @min(@as(i32, @intFromFloat(fx * res)), minimap_res - 1);
            const cy: i32 = @min(@as(i32, @intFromFloat(fy * res)), minimap_res - 1);
            const size: i32 = @max(@as(i32, @intFromFloat(t.map_size)), 1);
            const half = @divTrunc(size, 2);
            const x0 = std.math.clamp(cx - half, 0, minimap_res - 1);
            const y0 = std.math.clamp(cy - half, 0, minimap_res - 1);
            const x1 = std.math.clamp(cx - half + size, 0, minimap_res - 1);
            const y1 = std.math.clamp(cy - half + size, 0, minimap_res - 1);
            const w: f32 = @floatFromInt(x1 - x0);
            const h: f32 = @floatFromInt(y1 - y0);
            if (w <= 0 or h <= 0) continue;
            var y = y0;
            while (y < y1) : (y += 1) {
                var x = x0;
                while (x < x1) : (x += 1) {
                    const dx: f32 = @floatFromInt(x - cx);
                    const dy: f32 = @floatFromInt(y - cy);
                    const f = 1.5 - (dx * dx * 2 / (w * w) + dy * dy * 2 / (h * h));
                    if (f < 0) continue;
                    const i: usize = @intCast((y * minimap_res + x) * 4);
                    const s = src[i..][0..4];
                    if (s[3] == 0) continue;
                    const d = self.map_pixels[i..][0..4];
                    for (0..3) |c| {
                        const v: u8 = if (f < 1) @intFromFloat(@as(f32, @floatFromInt(s[c])) * f) else s[c];
                        d[c] |= v;
                    }
                    d[3] = 255;
                }
            }
        }
    }

    /// A map sprite's texels on the map grid, loaded once.
    pub fn mapSprite(self: *Minimap, name: []const u8) ?[]const u8 {
        var buf: [64]u8 = undefined;
        if (name.len > buf.len) return null;
        const key = std.ascii.lowerString(buf[0..name.len], name);
        if (self.map_sprites.get(key)) |v| return v;
        const hd = if (state.hud) |*h| h else return null;
        const texels = layerTexels(hd, key);
        const owned = state.gpa.dupe(u8, key) catch {
            if (texels) |t| state.gpa.free(t);
            return null;
        };
        self.map_sprites.put(state.gpa, owned, texels) catch {
            state.gpa.free(owned);
            if (texels) |t| state.gpa.free(t);
            return null;
        };
        return texels;
    }

    pub fn scan(self: *Minimap, m: *const MapState, explore: bool) void {
        self.visible = @splat(false);
        const res: f32 = minimap_res;
        const span = m.radius * 2;
        for (m.world.entities.items) |*e| {
            if (!e.alive or !viewTeam(m, e.team)) continue;
            if (e.object_type == null) continue;
            const sr = m.world.scanRange(e);
            if (sr <= 0) continue;
            const p = toRender(e.position);
            const cx = (p[0] - (m.center[0] - m.radius)) / span * res;
            const cy = (p[2] - (m.center[2] - m.radius)) / span * res;
            // The same cells the simulation sees by, reaching up to two
            // past the range.
            const area = sim.World.ScanArea.init(m.world.bounds, e.position, sr);
            const reach = if (area.grid) |g| sr + 2 * g.cell else sr;
            const cr = reach / span * res;
            const x0: i32 = @intFromFloat(std.math.clamp(@floor(cx - cr), 0, res - 1));
            const x1: i32 = @intFromFloat(std.math.clamp(@ceil(cx + cr), 0, res - 1));
            const y0: i32 = @intFromFloat(std.math.clamp(@floor(cy - cr), 0, res - 1));
            const y1: i32 = @intFromFloat(std.math.clamp(@ceil(cy + cr), 0, res - 1));
            var y = y0;
            while (y <= y1) : (y += 1) {
                var x = x0;
                while (x <= x1) : (x += 1) {
                    const wx = (@as(f32, @floatFromInt(x)) + 0.5) / res * span + m.center[0] - m.radius;
                    const wz = (@as(f32, @floatFromInt(y)) + 0.5) / res * span + m.center[2] - m.radius;
                    // Render space has z the other way round.
                    if (area.covers(.{ wx, 0, -wz })) self.visible[@intCast(y * minimap_res + x)] = true;
                }
            }
        }
        // RadarComponent::Render (0x4e8f40) draws the fog layer only with
        // the game's fog on and the shroud layer only with its shroud on
        // (instant action settings).
        const fog_on = m.world.fog and (if (state.skirmish) |sk| sk.fog else true);
        const shroud_on = if (state.skirmish) |sk| sk.shroud else true;
        for (&self.explored, self.visible, 0..) |*ex, v, i| {
            if (v and explore) ex.* = true;
            if (!v and !fog_on and (ex.* or !shroud_on)) {
                self.pixels[i * 4 ..][0..4].* = .{ 0, 0, 0, 0 };
                continue;
            }
            // RadarComponent::UpdateScanGridSprite: clear where seen now;
            // elsewhere the fog sprite's texel (the "fog" material: 30%
            // see-through) where seen before, else the shroud sprite's
            // (opaque, "alpha" material). Clear cells keep the fog's
            // colour, so its edge blends without a dark rim.
            const px = self.pixels[i * 4 ..][0..4];
            if (v or ex.*) {
                const alpha: u8 = if (v) 0 else fog_alpha;
                if (self.fog_texels) |f| px.* = .{ f[i * 4], f[i * 4 + 1], f[i * 4 + 2], alpha } else px.* = .{ 2, 4, 12, alpha };
            } else {
                if (self.shroud_texels) |s| px.* = s[i * 4 ..][0..4].* else px.* = .{ 2, 4, 12, 215 };
            }
        }
    }

    /// Whether any cell within `radius` of render point p is in view now.
    pub fn visibleNear(self: *const Minimap, m: *const MapState, p: math.Vec3, radius: f32) bool {
        const res: f32 = minimap_res;
        const span = m.radius * 2;
        const cx = (p[0] - (m.center[0] - m.radius)) / span * res;
        const cy = (p[2] - (m.center[2] - m.radius)) / span * res;
        const cr = @max(radius / span * res, 0.5);
        const x0: i32 = @intFromFloat(@max(@floor(cx - cr), 0));
        const x1: i32 = @intFromFloat(@min(@ceil(cx + cr), res - 1));
        const y0: i32 = @intFromFloat(@max(@floor(cy - cr), 0));
        const y1: i32 = @intFromFloat(@min(@ceil(cy + cr), res - 1));
        var y = y0;
        while (y <= y1) : (y += 1) {
            var x = x0;
            while (x <= x1) : (x += 1) {
                const dx = @as(f32, @floatFromInt(x)) + 0.5 - cx;
                const dy = @as(f32, @floatFromInt(y)) + 0.5 - cy;
                if (dx * dx + dy * dy <= (cr + 0.75) * (cr + 0.75) and self.visible[@intCast(y * minimap_res + x)]) return true;
            }
        }
        return false;
    }

    /// Whether minimap cell under render point p was ever seen.
    pub fn exploredAt(self: *const Minimap, m: *const MapState, p: math.Vec3) bool {
        const fx = (p[0] - (m.center[0] - m.radius)) / (m.radius * 2);
        const fy = (p[2] - (m.center[2] - m.radius)) / (m.radius * 2);
        if (fx < 0 or fx >= 1 or fy < 0 or fy >= 1) return false;
        const x: usize = @intFromFloat(fx * minimap_res);
        const y: usize = @intFromFloat(fy * minimap_res);
        return self.explored[y * minimap_res + x];
    }
};

/// The radius within which an object of type `t` suppresses warp:
/// planets their radius times cfgPLANET_DEWARP_RADIUS_MULTIPLIER, black
/// holes theirs times cfgBLACKHOLE_DEWARP_RADIUS_MULTIPLIER (without
/// model size data, their GravityRadius); 0 for anything else.
pub fn warpSuppressionRadius(t: *const sim.types.ObjectType) f32 {
    return state.path_cfg.dewarp.radius(t);
}

/// A HUD sprite's pixels resampled to the minimap grid (RGBA), with the
/// game's magenta colour key as transparent; null if it can't be loaded.
pub fn layerTexels(hd: *const render.hud.Hud, name: []const u8) ?[]u8 {
    const sp = hd.sprites.sprite(name) orelse return null;
    var img = hd.index.load(state.gpa, state.io, sp.texture) catch return null;
    defer img.deinit(state.gpa);
    const out = state.gpa.alloc(u8, minimap_res * minimap_res * 4) catch return null;
    const uv = sp.uv(@floatFromInt(img.width), @floatFromInt(img.height));
    for (0..minimap_res) |y| for (0..minimap_res) |x| {
        const fu = uv[0] + (uv[2] - uv[0]) * (@as(f32, @floatFromInt(x)) + 0.5) / minimap_res;
        const fv = uv[1] + (uv[3] - uv[1]) * (@as(f32, @floatFromInt(y)) + 0.5) / minimap_res;
        const sx: usize = @min(@as(usize, @intFromFloat(@max(fu * @as(f32, @floatFromInt(img.width)), 0))), img.width - 1);
        const sy: usize = @min(@as(usize, @intFromFloat(@max(fv * @as(f32, @floatFromInt(img.height)), 0))), img.height - 1);
        const s = img.pixels[(sy * img.width + sx) * 4 ..][0..4];
        const d = out[(y * minimap_res + x) * 4 ..][0..4];
        d.* = s.*;
        if (s[0] == 255 and s[1] == 0 and s[2] == 255) d[3] = 0;
    };
    return out;
}

/// Whether the player shares team `team`'s sight: team 1 and the teams
/// mutually allied with it now. Team::SimulateAll (0x495a40) rebuilds
/// each team's visible-teams mask every step from the current relations
/// (both sides at 2, or GiveView), so alliances a script makes count at
/// once (fed01's intro shares team 8's sight).
pub fn viewTeam(m: *const MapState, team: i32) bool {
    return friendly(m, team);
}

/// Whether the player sees `e` now: a team whose sight it shares (`viewTeam`) owns it
/// or has it in its own sensors' range.
pub fn playerSees(m: *const MapState, e: *const sim.Entity) bool {
    if (viewTeam(m, e.team)) return true;
    for (1..sim.economy.max_teams) |t| {
        if (viewTeam(m, @intCast(t)) and e.seenByOwn(@intCast(t))) return true;
    }
    return false;
}

/// The player's team (1) and its allies.
pub fn friendly(m: *const MapState, team: i32) bool {
    if (team == 1) return true;
    if (team <= 0 or team >= sim.economy.max_teams) return false;
    const t: usize = @intCast(team);
    return m.world.allied[1][t] and m.world.allied[t][1];
}

/// Whether a filter setting (0 all, 1 allied, 2 enemy, 3 neutral) shows
/// an object of `team`.
pub fn filterShows(m: *const MapState, filter: u2, team: i32) bool {
    return switch (filter) {
        0 => true,
        1 => friendly(m, team),
        2 => !friendly(m, team) and team > 0 and !(team < sim.economy.max_teams and m.world.neutral[1][@intCast(team)]),
        3 => team <= 0 or (team < sim.economy.max_teams and m.world.neutral[1][@intCast(team)]),
    };
}

pub fn drawMinimap(m: *const MapState, hd: *render.hud.Hud, u: *const render.ui.Ui) void {
    const panel = hd.rect("minimapPanelArea") orelse return;
    const disp = hd.rect("minimapDisplayArea") orelse return;
    const area = offset(panel, disp);
    const win = minimapArea() orelse return;
    const white = [4]f32{ 1, 1, 1, 1 };
    addButton(.{ .x = win.x, .y = win.y, .w = win.w, .h = win.h, .action = .minimap });
    _ = hd.drawSprite(u, spriteKey(hd, "minimapBackgroundSprite", "map_background"), area, white);

    const span = m.radius * 2;
    const scale = area.w / span;
    const Pt = struct { x: f32, y: f32 };
    const toMap = struct {
        pub fn f(mm: *const MapState, a: render.ui.Rect, p: math.Vec3) ?Pt {
            const fx = (p[0] - (mm.center[0] - mm.radius)) / (mm.radius * 2);
            const fy = (p[2] - (mm.center[2] - mm.radius)) / (mm.radius * 2);
            if (fx < 0 or fx > 1 or fy < 0 or fy > 1) return null;
            return .{ .x = a.x + fx * a.w, .y = a.y + fy * a.h };
        }
    }.f;
    const dot = struct {
        pub fn f(uu: *const render.ui.Ui, w: *const render.ui.Texture, c: Pt, size: f32, col: [4]f32) void {
            const p0 = uu.toWindow(c.x - size / 2, c.y - size / 2);
            uu.fillWindow(w, p0[0], p0[1], size * uu.scale, size * uu.scale, col);
        }
    }.f;

    // The cached map: no-warp zones and nebulae (additive, like the
    // game's "warpSuppression" and "map" sprites).
    if (state.minimap.map_tex) |*t| u.drawBlended(t, area, .{ .x = 0, .y = 0, .w = minimap_res, .h = minimap_res }, white, true);

    // Planets, moons and other fixtures where explored (under the fog).
    for (m.world.entities.items) |*e| {
        if (!e.alive) continue;
        const t = e.object_type orelse continue;
        if (t.kind == .ship or sim.types.isStation(t.kind)) continue;
        const p = toRender(e.position);
        if (!state.minimap.exploredAt(m, p)) continue;
        const c = toMap(m, area, p) orelse continue;
        const col: [4]f32 = if (t.resource != null) .{ 0.55, 0.75, 1, 1 } else if (t.kind == .planet) .{ 0.6, 0.62, 0.66, 1 } else continue;
        dot(u, &hd.white, c, if (t.kind == .planet) @max(t.radius * 2 * scale, 8) else 5, col);
    }
    if (state.minimap.tex) |*t| u.draw(t, area, .{ .x = 0, .y = 0, .w = minimap_res, .h = minimap_res }, white);

    // Ships and stations the player can see, in team colours, filtered.
    for (m.world.entities.items) |*e| {
        if (!e.alive) continue;
        const t = e.object_type orelse continue;
        const station = sim.types.isStation(t.kind);
        if (t.kind != .ship and !station) continue;
        if (!playerSees(m, e)) continue;
        if (!filterShows(m, if (station) state.minimap.station_filter else state.minimap.ship_filter, e.team)) continue;
        const c = toMap(m, area, toRender(e.position)) orelse continue;
        const tc = m.team_rgb[@intCast(std.math.clamp(e.team, 0, sim.economy.max_teams - 1))];
        dot(u, &hd.white, c, if (station) 8 else 5, .{ tc[0], tc[1], tc[2], 1 });
    }

    // Message marks (RenderMessageMarks): shrinking circles round where
    // events happened, drawn as 20-sided outlines (DrawCircle2D).
    {
        const dt: f32 = @floatCast(@min(sapp.frameDuration(), 0.25));
        var k: usize = 0;
        while (k < state.mark_count) {
            const mk = &state.marks[k];
            mk.timer += dt;
            mk.left -= dt;
            while (mk.timer > mk.shrink) {
                mk.timer -= mk.shrink;
                mk.current -= 1;
            }
            if (mk.current < 1) {
                if (mk.left <= 0) {
                    std.mem.copyForwards(MessageMark, state.marks[k .. state.mark_count - 1], state.marks[k + 1 .. state.mark_count]);
                    state.mark_count -= 1;
                    continue;
                }
                mk.current = mk.radius;
            }
            k += 1;
            const cx = area.x + (mk.at[0] - (m.center[0] - m.radius)) / span * area.w;
            const cy = area.y + (mk.at[2] - (m.center[2] - m.radius)) / span * area.h;
            const r = mk.current + 1;
            const segs: usize = 20;
            const col: [4]f32 = .{ mk.colour[0], mk.colour[1], mk.colour[2], 1 };
            for (0..segs) |seg| {
                const a0 = @as(f32, @floatFromInt(seg)) / segs * std.math.tau;
                const a1 = @as(f32, @floatFromInt(seg + 1)) / segs * std.math.tau;
                const p0: Pt = .{ .x = cx + @cos(a0) * r, .y = cy + @sin(a0) * r };
                const p1: Pt = .{ .x = cx + @cos(a1) * r, .y = cy + @sin(a1) * r };
                const len = @sqrt((p1.x - p0.x) * (p1.x - p0.x) + (p1.y - p0.y) * (p1.y - p0.y));
                const steps: usize = @intFromFloat(@max(@min(len, 200), 1));
                for (0..steps) |st| {
                    const f = @as(f32, @floatFromInt(st)) / @as(f32, @floatFromInt(steps));
                    dot(u, &hd.white, .{ .x = p0.x + (p1.x - p0.x) * f, .y = p0.y + (p1.y - p0.y) * f }, 1, col);
                }
            }
        }
    }

    // The camera's view on the ground: the window's corners projected.
    const sw = sapp.widthf();
    const sh = sapp.heightf();
    const corners = [4][2]f32{ .{ 0, 0 }, .{ sw, 0 }, .{ sw, sh }, .{ 0, sh } };
    var ground: [4]math.Vec3 = undefined;
    var ok = true;
    for (corners, 0..) |c, i| {
        ground[i] = groundPointAt(c[0], c[1], 0) orelse blk: {
            ok = false;
            break :blk .{ 0, 0, 0 };
        };
    }
    if (ok) for (0..4) |i| {
        const a = ground[i];
        const b = ground[(i + 1) % 4];
        // Dotted segment, clipped to the minimap.
        const fa: Pt = .{ .x = area.x + (a[0] - (m.center[0] - m.radius)) / span * area.w, .y = area.y + (a[2] - (m.center[2] - m.radius)) / span * area.h };
        const fb: Pt = .{ .x = area.x + (b[0] - (m.center[0] - m.radius)) / span * area.w, .y = area.y + (b[2] - (m.center[2] - m.radius)) / span * area.h };
        const len = @sqrt((fb.x - fa.x) * (fb.x - fa.x) + (fb.y - fa.y) * (fb.y - fa.y));
        const steps: usize = @intFromFloat(@min(len / 1.5, 2000));
        for (0..steps + 1) |k| {
            const f = if (steps == 0) 0 else @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(steps));
            const q: Pt = .{ .x = fa.x + (fb.x - fa.x) * f, .y = fa.y + (fb.y - fa.y) * f };
            if (q.x < area.x or q.x > area.x + area.w or q.y < area.y or q.y > area.y + area.h) continue;
            dot(u, &hd.white, q, 2, .{ 1, 1, 1, 0.85 });
        }
    };

    // RadarComponent::RenderOffMap (0x4eac10): black over the strips
    // beside the map's shorter side.
    if (m.world.bounds) |b| {
        const black = [4]f32{ 0, 0, 0, 1 };
        const px: render.ui.Rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 };
        const sx = (1 - (b[1][0] - b[0][0]) / span) / 2 * area.w;
        const sy = (1 - (b[1][2] - b[0][2]) / span) / 2 * area.h;
        if (sx > 0.5) {
            u.draw(&hd.white, .{ .x = area.x, .y = area.y, .w = sx, .h = area.h }, px, black);
            u.draw(&hd.white, .{ .x = area.x + area.w - sx, .y = area.y, .w = sx, .h = area.h }, px, black);
        }
        if (sy > 0.5) {
            u.draw(&hd.white, .{ .x = area.x, .y = area.y, .w = area.w, .h = sy }, px, black);
            u.draw(&hd.white, .{ .x = area.x, .y = area.y + area.h - sy, .w = area.w, .h = sy }, px, black);
        }
    }

    // Filter buttons, cycling all / allied / enemy / neutral.
    const filters = [_]struct { area: []const u8, sprite: []const u8, tip: []const u8, tip_text: []const u8, action: @FieldType(HudButton, "action"), value: u2, states: [4][2][]const u8 }{
        .{ .area = "minimapShipFilterArea", .sprite = "mapfilter_ship_button", .tip = "GUI_MM_SHIPS_TOOLTIP", .tip_text = "Ship filter", .action = .ship_filter, .value = state.minimap.ship_filter, .states = .{
            .{ "GUI_MM_ALL_SHIPS_VISIBLE", "All ships visible" },     .{ "GUI_MM_ALLIED_SHIPS_VISIBLE", "Allied ships visible" },
            .{ "GUI_MM_ENEMY_SHIPS_VISIBLE", "Enemy ships visible" }, .{ "GUI_MM_NEUTRAL_SHIPS_VISIBLE", "Neutral ships visible" },
        } },
        .{ .area = "minimapStationFilterArea", .sprite = "mapfilter_station_button", .tip = "GUI_MM_STATIONS_TOOLTIP", .tip_text = "Station filter", .action = .station_filter, .value = state.minimap.station_filter, .states = .{
            .{ "GUI_MM_ALL_STATIONS_VISIBLE", "All stations visible" },     .{ "GUI_MM_ALLIED_STATIONS_VISIBLE", "Allied stations visible" },
            .{ "GUI_MM_ENEMY_STATIONS_VISIBLE", "Enemy stations visible" }, .{ "GUI_MM_NEUTRAL_STATIONS_VISIBLE", "Neutral stations visible" },
        } },
    };
    for (filters, 0..) |fl, i| if (hd.rect(fl.area)) |r| {
        const a = offset(panel, r);
        const p0 = u.toWindow(a.x, a.y);
        const button: HudButton = .{ .x = p0[0], .y = p0[1], .w = a.w * u.scale, .h = a.h * u.scale, .action = fl.action };
        const hot = button.contains(state.mouse[0], state.mouse[1]);
        _ = hd.drawSprite(u, fl.sprite, a, buttonTint(hot));
        addButton(button);
        {
            // MapRadar: the filter's name and setting; verbose
            // GUI_MM_<SHIPS|STATIONS>_VTOOLTIP.
            const st = fl.states[fl.value];
            var vb: [48]u8 = undefined;
            const vkey = std.fmt.bufPrint(&vb, "{s}_VTOOLTIP", .{fl.tip[0 .. fl.tip.len - "_TOOLTIP".len]}) catch "";
            const vt = uiString(vkey, "");
            showTooltip(hd, u, hoverTime(10 + @as(u32, @intCast(i)), hot), &.{ uiString(fl.tip, fl.tip_text), uiString(st[0], st[1]) }, if (vt.len > 0) &.{vt} else &.{});
        }
    };
}

/// Right-click on the minimap: the selected ships go to that point of
/// the map, at warp unless Alt is held.
pub fn minimapOrder() void {
    const m = if (state.map) |*mm| mm else return;
    const r = minimapArea() orelse return;
    const fx = (state.mouse[0] - r.x) / r.w;
    const fy = (state.mouse[1] - r.y) / r.h;
    if (fx < 0 or fx > 1 or fy < 0 or fy > 1) return;
    var movers: std.ArrayList(usize) = .empty;
    defer movers.deinit(state.gpa);
    ownMovers(m, &movers);
    if (movers.items.len == 0) return;
    var spacing: f32 = 0;
    for (movers.items) |i| spacing = @max(spacing, modelRadius(&m.placed.items[i]) * 2.2);
    const target = clampToMap(m, .{ m.center[0] - m.radius + fx * m.radius * 2, 0, m.center[2] - m.radius + fy * m.radius * 2 });
    orderMoveTo(m, movers.items, target, spacing, !state.alt);
    voice(m, movers.items[0], .move);
}

/// Window rectangle of the minimap's display area.
pub fn minimapArea() ?render.ui.Rect {
    const hd = if (state.hud) |*x| x else return null;
    const panel = hd.rect("minimapPanelArea") orelse return null;
    const disp = hd.rect("minimapDisplayArea") orelse return null;
    const p0 = state.hud_ui.toWindow(panel.x + disp.x, panel.y + disp.y);
    return .{ .x = p0[0], .y = p0[1], .w = disp.w * state.hud_ui.scale, .h = disp.h * state.hud_ui.scale };
}
