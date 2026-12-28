//! The interface methods that read or change the game world, backed by
//! the sim. Handles are entity ids (0 = none). Semantics follow the
//! original's implementations in Armada2.exe (docs/re/mission-scripts.md).
//!
//! Object labels and path names are the map's (BZN). Paths are named
//! point lists; `Goto`, `SetPosition`, `BuildObject` and `Patrol` take
//! them. Team relations are 0 enemy, 1 neutral, 2 ally (one-sided, like
//! the game's `Team::SetRelation`).
//!
//! Not modelled yet, answered so that missions keep running:
//! - a planet's civilian population only colours its atmosphere;
//! - the switches listed with "Engine switches" below do nothing.
//! `AI_Team_Load_AIP` reads the AIP file into the team's plan (build list
//! and settings, see sim/aip.zig).

const std = @import("std");
const Allocator = std.mem.Allocator;
const sim = @import("../sim/world.zig");
const types = sim.types;
const World = sim.World;
const bzn = @import("../formats/bzn.zig");
const economy = @import("../sim/economy.zig");
const fmath = @import("../sim/fmath.zig");
const aip = @import("../sim/aip.zig");
const Entity = sim.Entity;
const space = @import("space.zig");

/// A group of ships a script commands (`CreateNew*Fleet`), keyed by the
/// address of the object the script holds.
pub const Fleet = struct {
    kind: Kind,
    ships: std.ArrayList(u32) = .empty,
    destination: ?[3]f32 = null,
    /// AIFleet::TryToWarp (+0xbc) and SetStayInFormationWhileMoving
    /// (+0xbd): SendFleet (0x4423a0) gives the ships AI command 0x2b
    /// (go at warp) instead of 4 and asks FormationManager to keep them
    /// in formation.
    try_warp: bool = false,
    stay_in_formation: bool = false,
    /// MoveFleet::SetFormation (+0x18): the formation it forms up in
    /// (FormationManager::FormFormation). Kept; we use a square.
    formation: i32 = 0,

    pub const Kind = enum { siege, move, attack, defend };
};

/// A point a cutscene camera uses: a path (walked along), an object
/// (followed) or a fixed point.
pub const Anchor = union(enum) {
    path: *const bzn.Path,
    object: u32,
    point: [3]f32,
};

/// A cutscene shot: the camera at `eye` (moving along a path at `speed`
/// units per second), looking at `target` (else along its way).
pub const Shot = struct {
    eye: Anchor,
    target: ?Anchor = null,
    speed: f32 = 0,
    /// Counts up with every new shot, so a frontend notices it.
    serial: u32 = 0,

    /// How long the camera move takes. The game's camera tracks keep a
    /// float position along the path whose whole part is the point index
    /// (Cineractive::mAdvance), so `speed` is path segments a second,
    /// whatever their length: n points take (n - 1) / speed seconds.
    pub fn seconds(self: Shot) ?f32 {
        const p = switch (self.eye) {
            .path => |p| p,
            else => return null,
        };
        if (self.speed <= 0 or p.points.len < 2) return null;
        return @as(f32, @floatFromInt(p.points.len - 1)) / self.speed;
    }
};

/// What the mission shows and plays. A frontend (mapview) draws the texts,
/// the fade, the objectives and the camera every frame, and takes the
/// queued sounds and music.
/// Most per-segment speed modifiers kept for a cutscene eye path.
pub const max_speed_mods = 64;

pub const Presentation = struct {
    /// `alpha` scales the colour (SingleOverlayText +0xa0); while
    /// `rising` it grows by 1/s to 1, otherwise it falls by 1/s and the
    /// text goes at 0 (OverlayText::AlwaysGameSimulate).
    pub const Text = struct { id: i32, subtitle: bool, x: i32, y: i32, text: []const u8, alpha: f32 = 1, rising: bool = true };
    texts: std.ArrayList(Text) = .empty,
    /// Screen darkness 0..1, heading for `fade_target` at `fade_rate`/s
    /// once `fade_delay` has run out (the game's ScreenFade: a fade-out
    /// starts clear and stays dark when done; a fade-in starts dark and
    /// is removed when done).
    fade: f32 = 0,
    /// SetClippingDistance (0x457890): CINERACTIVE_FAR_CLIPPING_PLANE,
    /// the cutscene camera's far plane; null until a script sets it.
    far_clip: ?f32 = null,
    fade_target: f32 = 0,
    fade_rate: f32 = 1,
    fade_delay: f32 = 0,
    /// A fade is under way (a script may wait for it).
    fade_running: bool = false,
    objectives: []const u8 = "",
    objectives_visible: bool = false,
    /// Times the script has set the objectives' visibility: every call
    /// shows or hides the box again (ObjectivesDisplay::SetIsHidden), even
    /// when the player closed it since.
    objectives_calls: u32 = 0,
    /// Bit n: objective n completed.
    objectives_done: u32 = 0,
    /// Sound files to start (taken by the frontend).
    sounds: std.ArrayList(Sound) = .empty,
    /// Audio messages to cut off (StopAudioMessage ids; taken by the
    /// frontend).
    stopped: std.ArrayList(i32) = .empty,
    /// Music to switch to (taken by the frontend).
    music: ?[]const u8 = null,
    cineractive: bool = false,
    shot: ?Shot = null,
    /// CineractiveConstantSpeed (Cineractive +0x4 and the per-segment speed
    /// modifiers at +0x14, Cineractive::SetPointSpeedModifiers 0x64c2f0):
    /// when on, the eye path's segment i is crossed `speed_mods[i]` times
    /// as fast (the first segment's length over its own), so the camera
    /// keeps one speed along the path. Kept until the next
    /// CineractiveStart; later shots use the same modifiers.
    constant_speed: bool = false,
    speed_mods: [max_speed_mods]f32 = @splat(1),
    speed_mods_len: u32 = 0,

    camera_offset: [3]f32 = .{ 0, 0, 0 },
    /// The offset is in the eye's own frame (x right, y up, z its front)
    /// rather than in world axes (Cineractive::mUpdate 0x64c020).
    camera_offset_relative: bool = false,
    /// Distance from the camera beyond which cutscenes cull objects (the
    /// script's SetObjectCullingDistance); null: the configured default.
    culling_distance: ?f32 = null,
    /// Point the camera should centre on (taken by the frontend).
    center_on: ?[3]f32 = null,
    /// A script waits for the Enter key.
    waiting_for_enter: bool = false,
    /// Message box text (MessageDisplay_Set_Text_From_File) and how long
    /// it stays.
    message: []const u8 = "",
    message_left: f32 = 0,
    /// Team status line (SetTeamText).
    team_text: []const u8 = "",
    /// Show what the player's cargo ships have delivered to this team
    /// (ShowTradesTo; 0: nothing shown).
    trade_team: i32 = 0,
    /// Sound-effect volume scale (MuteSounds; AudioManager +0xc). Mission
    /// voice-overs are not scaled.
    sound_scale: f32 = 1,
    /// Background geometry the script switched to (the sky's ODF name,
    /// Starfield_Load_Background_Geometry); taken by the viewer.
    background: ?[]const u8 = null,
    /// A new starfield ODF (Starfield_Load_New_Background_Geometry sets
    /// STARFIELD_ODF_NAME and reruns Starfield_Initialize); taken by the
    /// viewer.
    starfield: ?[]const u8 = null,
    /// The cinematic movie playing in the portrait view (a bink under
    /// animations/; PlayCinematicMovie), until the host ends it; game
    /// sounds are paused meanwhile (AudioManager::PauseAudio).
    movie: ?[]const u8 = null,
    /// Whether the player may save (DisableSave / EnableSave).
    save_enabled: bool = true,
    /// Whether multiplayer chat is off (DisableChat).
    chat_disabled: bool = false,
    /// SetCameraZoom: the camera manager's zoom, for the viewer.
    camera_zoom: ?f32 = null,
    /// ClearShroud: the explored map goes back to unexplored.
    clear_shroud: bool = false,
    /// Minimap pings: where, and seconds left.
    pings: std.ArrayList(Ping) = .empty,

    pub const Ping = struct { at: [3]f32, left: f32 };
    /// A sound to start: the file and, for audio messages, their id (0:
    /// none) so they can be stopped.
    pub const Sound = struct { file: []const u8, id: i32 = 0 };

    /// The eye's position along a path of `n` points `time` seconds into
    /// the shot, as a fractional point index (Cineractive::mAdvance
    /// 0x64c4a0: `speed` segments a second, times the segment's modifier
    /// when constant speed is on).
    pub fn pathT(self: *const Presentation, n: usize, speed: f32, time: f32) f32 {
        if (n < 2 or speed <= 0) return 0;
        const last: f32 = @floatFromInt(n - 1);
        if (!self.constant_speed or self.speed_mods_len == 0) return @min(speed * @max(time, 0), last);
        var left = @max(time, 0);
        for (0..n - 1) |i| {
            const m = self.speed_mods[@min(i, self.speed_mods_len - 1)];
            const seg = 1 / (speed * @max(m, 1e-6));
            if (left < seg) return @as(f32, @floatFromInt(i)) + left / seg;
            left -= seg;
        }
        return last;
    }

    /// How long the current shot's camera move takes (null: no path move).
    pub fn shotSeconds(self: *const Presentation) ?f32 {
        const shot = self.shot orelse return null;
        const p = switch (shot.eye) {
            .path => |p| p,
            else => return null,
        };
        if (shot.speed <= 0 or p.points.len < 2) return null;
        if (!self.constant_speed or self.speed_mods_len == 0) return shot.seconds();
        var total: f32 = 0;
        for (0..p.points.len - 1) |i| total += 1 / (shot.speed * @max(self.speed_mods[@min(i, self.speed_mods_len - 1)], 1e-6));
        return total;
    }

    /// Cineractive::SetPointSpeedModifiers: from the current eye path;
    /// without one (or with one point) constant speed goes off.
    fn setSpeedModifiers(self: *Presentation) void {
        const p = if (self.shot) |shot| switch (shot.eye) {
            .path => |p| p,
            else => null,
        } else null;
        const pts = if (p) |x| x.points else &[_][3]f32{};
        if (pts.len < 2) {
            self.constant_speed = false;
            return;
        }
        const n = @min(pts.len - 1, max_speed_mods);
        const first = segLen(pts[0], pts[1]);
        self.speed_mods[0] = 1;
        for (1..n) |i| {
            const l = segLen(pts[i], pts[i + 1]);
            self.speed_mods[i] = if (l > 0) first / l else 1;
        }
        self.speed_mods_len = @intCast(n);
    }

    fn segLen(a: [3]f32, b: [3]f32) f32 {
        const d = [3]f32{ b[0] - a[0], b[1] - a[1], b[2] - a[2] };
        return @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
    }

    pub fn deinit(self: *Presentation, gpa: Allocator) void {
        self.texts.deinit(gpa);
        self.sounds.deinit(gpa);
        self.stopped.deinit(gpa);
        self.pings.deinit(gpa);
    }

    pub fn update(self: *Presentation, dt: f32) void {
        self.updateFade(dt);
        self.message_left = @max(self.message_left - dt, 0);
        self.updateRest(dt);
    }

    /// The fade alone: the game runs it even while the objectives screen
    /// pauses everything else (ScreenFade::AlwaysGameSimulate).
    pub fn updateFade(self: *Presentation, dt: f32) void {
        // Titles fade in and out at 1/s, also while paused.
        var i: usize = 0;
        while (i < self.texts.items.len) {
            const t = &self.texts.items[i];
            if (t.rising) {
                t.alpha = @min(t.alpha + dt, 1);
            } else {
                t.alpha -= dt;
                if (t.alpha <= 0) {
                    _ = self.texts.orderedRemove(i);
                    continue;
                }
            }
            i += 1;
        }
        // ScreenFade is on the display list of the cutscene view only
        // (AddView(2) in its constructor, 0x507506): between cutscenes a
        // fade stands still and is not drawn.
        if (self.fade_running and self.cineractive) {
            if (self.fade_delay > 0) {
                self.fade_delay -= dt;
            } else {
                if (self.fade < self.fade_target) self.fade = @min(self.fade_target, self.fade + self.fade_rate * dt);
                if (self.fade > self.fade_target) self.fade = @max(self.fade_target, self.fade - self.fade_rate * dt);
                if (self.fade == self.fade_target) self.fade_running = false;
            }
        }
    }

    /// How dark the screen is: only cutscenes show a fade.
    pub fn darkness(self: *const Presentation) f32 {
        return if (self.cineractive) self.fade else 0;
    }

    fn updateRest(self: *Presentation, dt: f32) void {
        var i: usize = 0;
        while (i < self.pings.items.len) {
            self.pings.items[i].left -= dt;
            if (self.pings.items[i].left <= 0) {
                _ = self.pings.orderedRemove(i);
            } else i += 1;
        }
    }
};

/// How far an attack or siege fleet looks for targets around itself.
const fleet_engage_range: f32 = 2000;

/// What the scripts can set that the sim does not keep.
const Extra = struct {
    perceived_team: ?i32 = null,
    race: ?[]const u8 = null,
    civ_pop: i32 = 0,
};

pub const Game = struct {
    /// Saved games: links to the world, the install and the map are set
    /// up again on load. `strings` owns its copies (gpa) and is only an
    /// intern cache: a loaded game keeps the one made at start, and the
    /// strings the save refers to are copied into the mission's arena.
    pub const serial_skip = .{ "world", "table", "paths", "assets", "text_arena", "strings" };

    gpa: Allocator,
    world: *World,
    /// For units the scripts create.
    table: ?*types.Table = null,
    /// The map's paths.
    paths: []const bzn.Path = &.{},
    extra: std.AutoHashMapUnmanaged(u32, Extra) = .empty,
    /// Interned strings (race names, mission texts), each with its NUL.
    strings: std.ArrayList([]u8) = .empty,
    /// Strings copied into the mission DLLs' memory, by text.
    guest_strings: std.StringHashMapUnmanaged(u32) = .empty,
    fleets: std.AutoArrayHashMapUnmanaged(u32, Fleet) = .empty,
    /// SetPathType: a path's type (AiPath +0x8) by its index in `paths`,
    /// overriding the map's; type 2 loops (Patrol sets it).
    path_types: std.AutoArrayHashMapUnmanaged(u32, u32) = .empty,
    /// Set by `SucceedMission` / `FailMission`.
    outcome: ?Outcome = null,
    /// Ids for audio messages, music, titles and subtitles.
    next_id: i32 = 1,
    /// `GetFirstCraft` / `GetNextCraft` position.
    craft_cursor: usize = 0,
    /// `RandomGetUnsigned` (deterministic).
    rng: u32 = 0x9e3779b9,

    presentation: Presentation = .{},
    /// Sound lengths, objective texts, localized strings (optional).
    assets: ?*@import("assets.zig").Assets = null,
    /// For texts loaded from the install.
    text_arena: std.heap.ArenaAllocator = undefined,
    shot_serial: u32 = 0,
    /// Each team's AIP plan (AI_Team_Load_AIP), merged over its loads.
    plans: [economy.max_teams]aip.Plan = @splat(.{}),

    /// SucceedMission / FailMission: `at` is the mission time (the
    /// script's GetTime clock) from which the mission ends: the game
    /// stores it (AiMission +0xd8) and AiMission::Update (0x4018a0) calls
    /// DoEndOfMission once Get_Time() reaches it. Scripts pass GetTime()
    /// (or later) for it.
    pub const Outcome = struct { success: bool, at: f32 = 0, text: []const u8 };

    /// Missions set relations themselves: every team takes part.
    pub fn init(gpa: Allocator, world: *World, table: ?*types.Table, paths: []const bzn.Path) Game {
        world.active = @splat(true);
        return .{ .gpa = gpa, .world = world, .table = table, .paths = paths, .text_arena = .init(gpa) };
    }

    pub fn path(self: *const Game, name: []const u8) ?*const bzn.Path {
        for (self.paths) |*p| if (std.ascii.eqlIgnoreCase(p.name, name)) return p;
        return null;
    }

    fn pathType(self: *const Game, p: *const bzn.Path) u32 {
        const i: u32 = @intCast((@intFromPtr(p) - @intFromPtr(self.paths.ptr)) / @sizeOf(bzn.Path));
        // The map gives each path its type (the field after its points,
        // read into AiPath +0x8 by AiPath::Load 0x44f690).
        return self.path_types.get(i) orelse p.kind;
    }

    fn setPathType(self: *Game, p: *const bzn.Path, t: u32) void {
        const i: u32 = @intCast((@intFromPtr(p) - @intFromPtr(self.paths.ptr)) / @sizeOf(bzn.Path));
        self.path_types.put(self.gpa, i, t) catch {};
    }

    /// Point `index` of path `name`.
    pub fn pathPoint(self: *const Game, name: []const u8, index: usize) ?[3]f32 {
        const p = self.path(name) orelse return null;
        return if (index < p.points.len) p.points[index] else null;
    }

    pub fn resources(self: *Game, t: i32) ?*economy.Resources {
        if (t < 0 or t >= economy.max_teams) return null;
        return &self.world.teams[@intCast(t)];
    }

    /// Creates a unit of `odf` for `team` at `position`; its handle, or 0.
    pub fn build(self: *Game, odf: []const u8, t: i32, position: [3]f32) u32 {
        const table = self.table orelse return 0;
        const ty = table.get(odf) catch return 0;
        if (ty.missing) return 0;
        const e = sim.makeEntity(ty, t, position, 0, "");
        return self.world.spawn(e) catch 0;
    }

    pub fn setRelation(self: *Game, a: i32, b: i32, relation: u32) void {
        if (a < 0 or b < 0 or a >= economy.max_teams or b >= economy.max_teams) return;
        const i: usize = @intCast(a);
        const j: usize = @intCast(b);
        self.world.allied[i][j] = relation == 2 or i == j;
        self.world.neutral[i][j] = relation == 1;
    }

    /// Units within `radius` (on the ground plane) of `h`.
    pub fn countNear(self: *Game, h: u32, radius: f32, t: i32, odf: ?[]const u8) u32 {
        const c = (self.entity(h) orelse return 0).position;
        var n: u32 = 0;
        for (self.world.entities.items) |*e| {
            if (!counts(e, t, odf)) continue;
            const dx = e.position[0] - c[0];
            const dz = e.position[2] - c[2];
            n += @intFromBool(dx * dx + dz * dz <= radius * radius);
        }
        return n;
    }

    fn goTo(self: *Game, h: u32, to: [3]f32) void {
        const e = self.entity(h) orelse return;
        if (e.movement.canMove()) self.world.order(h, to);
    }

    fn resourceCall(self: *Game, name: []const u8, args: [*]const u32) ?u32 {
        const kinds = [_]struct { []const u8, []const u8 }{
            .{ "Dilithium", "dilithium" }, .{ "Metal", "metal" },
            .{ "Biomatter", "biomatter" }, .{ "Latinum", "latinum" },
        };
        const r = self.resources(@bitCast(args[0]));
        inline for (kinds) |k| {
            if (std.mem.eql(u8, name, "Get" ++ k[0])) return @bitCast(@as(i32, @intFromFloat(if (r) |x| @field(x, k[1]) else 0)));
            if (std.mem.eql(u8, name, "Set" ++ k[0])) {
                if (r) |x| @field(x, k[1]) = @floatFromInt(@as(i32, @bitCast(args[1])));
                return 0;
            }
            if (std.mem.eql(u8, name, "Add" ++ k[0])) {
                if (r) |x| @field(x, k[1]) = @max(0, @field(x, k[1]) + @as(f32, @floatFromInt(@as(i32, @bitCast(args[1])))));
                return 0;
            }
        }
        // Officers are a cap (World.updateOfficers): Set/Add change the
        // team's limit and return it; Get gives the officers left.
        if (std.mem.eql(u8, name, "GetOfficers")) return @bitCast(if (r) |x| x.officers else 0);
        if (std.mem.eql(u8, name, "SetOfficers") or std.mem.eql(u8, name, "AddOfficers")) {
            const t: i32 = @bitCast(args[0]);
            if (t <= 0 or t >= economy.max_teams) return @bitCast(@as(f32, 0));
            const ti: usize = @intCast(t);
            const v: f32 = @bitCast(args[1]);
            const w = self.world;
            w.officer_base[ti] = if (name[0] == 'S') v else @max(0, w.officer_base[ti] + v);
            w.updateOfficers();
            return @bitCast(w.officer_limit[ti]);
        }
        return null;
    }

    pub fn deinit(self: *Game) void {
        for (self.strings.items) |b| self.gpa.free(b);
        self.strings.deinit(self.gpa);
        self.guest_strings.deinit(self.gpa);
        self.extra.deinit(self.gpa);
        for (self.fleets.values()) |*f| f.ships.deinit(self.gpa);
        self.fleets.deinit(self.gpa);
        self.path_types.deinit(self.gpa);
        self.presentation.deinit(self.gpa);
        self.text_arena.deinit();
    }

    pub fn addFleet(self: *Game, addr: u32, class: []const u8) !void {
        const kind: Fleet.Kind = if (std.mem.startsWith(u8, class, "Siege")) .siege else if (std.mem.startsWith(u8, class, "Move")) .move else if (std.mem.startsWith(u8, class, "Attack")) .attack else .defend;
        try self.fleets.put(self.gpa, addr, .{ .kind = kind });
    }

    /// A fleet's virtual method; null if `addr` is not a fleet.
    pub fn fleetCall(self: *Game, addr: u32, name: []const u8, args: [*]const u32) ?u32 {
        const f = self.fleets.getPtr(addr) orelse return null;
        const eql = std.mem.eql;
        if (std.mem.startsWith(u8, name, "?_G") or std.mem.startsWith(u8, name, "?_E")) {
            f.ships.deinit(self.gpa);
            _ = self.fleets.swapRemove(addr);
            return addr;
        }
        if (eql(u8, name, "AddShip")) {
            if (self.entity(args[0]) != null and std.mem.indexOfScalar(u32, f.ships.items, args[0]) == null)
                f.ships.append(self.gpa, args[0]) catch {};
        } else if (eql(u8, name, "Disband")) {
            f.ships.clearRetainingCapacity();
            f.destination = null;
        } else if (eql(u8, name, "SetFleetDestination")) {
            // Vector3 by value: x, y, z on the stack.
            const to: [3]f32 = .{ @bitCast(args[0]), @bitCast(args[1]), @bitCast(args[2]) };
            f.destination = to;
            self.sendFleet(f, to);
        } else if (eql(u8, name, "TryToWarp")) {
            f.try_warp = args[0] & 0xff != 0;
        } else if (eql(u8, name, "SetStayInFormationWhileMoving")) {
            f.stay_in_formation = args[0] & 0xff != 0;
        } else if (eql(u8, name, "SetFormation")) {
            f.formation = @bitCast(args[0]);
        }
        // RemoveShip (protected), ProcessFleetAI: nothing yet.
        return 0;
    }

    /// AIFleet::SendFleet (0x4423a0): every ship goes, at warp if the
    /// fleet tries to warp; in formation (a square, leader first) if it
    /// stays in formation.
    fn sendFleet(self: *Game, f: *const Fleet, to: [3]f32) void {
        var ids: [sim.FormationGroup.max]u32 = undefined;
        var n: usize = 0;
        for (f.ships.items) |h| {
            const e = self.entity(h) orelse continue;
            if (!e.movement.canMove() or n == ids.len) continue;
            ids[n] = h;
            n += 1;
        }
        if (n == 0) return;
        if (f.stay_in_formation and n > 1) {
            var buf: [sim.FormationGroup.max * 64]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&buf);
            if (sim.formation.builtin(fba.allocator(), .sheet, n)) |form| {
                var offsets: [sim.FormationGroup.max][3]f32 = undefined;
                for (0..n) |i| offsets[i] = sim.formation.local(form, i);
                self.world.orderFormation(ids[0..n], offsets[0..n], to, f.try_warp);
                return;
            } else |_| {}
        }
        for (ids[0..n]) |h| if (f.try_warp) self.world.orderWarp(h, to) else self.world.order(h, to);
    }

    /// Per frame: fleets drop lost ships; idle ships of attack and siege
    /// fleets engage the nearest hostile their team sees.
    pub fn update(self: *Game) void {
        for (self.fleets.values()) |*f| {
            var i: usize = 0;
            while (i < f.ships.items.len) {
                if (self.entity(f.ships.items[i]) == null) {
                    _ = f.ships.swapRemove(i);
                } else i += 1;
            }
            if (f.kind != .attack and f.kind != .siege) continue;
            for (f.ships.items) |h| {
                const e = self.entity(h).?;
                if (e.goal != null or e.attack != null) continue;
                if (self.nearestHostile(e)) |t| self.world.orderAttack(h, t);
            }
        }
    }

    fn nearestHostile(self: *Game, e: *const Entity) ?u32 {
        var best: ?u32 = null;
        var best_d: f32 = fleet_engage_range * fleet_engage_range;
        for (self.world.entities.items) |*o| {
            if (!o.alive or !isUnit(o) or !self.world.hostile(e, o) or !o.seenBy(e.team)) continue;
            const dx = o.position[0] - e.position[0];
            const dz = o.position[2] - e.position[2];
            const d = dx * dx + dz * dz;
            if (d < best_d) {
                best_d = d;
                best = o.id;
            }
        }
        return best;
    }

    /// The live entity behind handle `h`.
    pub fn entity(self: *Game, h: u32) ?*Entity {
        const e = self.world.get(h) orelse return null;
        return if (e.alive) e else null;
    }

    fn extraOf(self: *Game, h: u32) ?*Extra {
        const r = self.extra.getOrPut(self.gpa, h) catch return null;
        if (!r.found_existing) r.value_ptr.* = .{};
        return r.value_ptr;
    }

    pub fn handleOf(self: *Game, label: []const u8) u32 {
        for (self.world.entities.items) |e| if (e.alive and std.ascii.eqlIgnoreCase(e.label, label)) return e.id;
        return 0;
    }

    pub fn perceivedTeam(self: *Game, e: *const Entity) i32 {
        if (self.extra.get(e.id)) |x| if (x.perceived_team) |t| return t;
        return World.ownerTeam(e);
    }

    fn race(self: *Game, e: *const Entity) []const u8 {
        if (self.extra.get(e.id)) |x| if (x.race) |r| return r;
        return if (e.object_type) |t| t.race else "";
    }

    /// A ship without crew: still there, belongs to no one in practice.
    pub fn isDerelict(e: *const Entity) bool {
        const t = e.object_type orelse return false;
        // A full crew is `maxCrew`, else what the craft costs in crew
        // (most ships only give the latter).
        return t.kind == .ship and World.maxCrew(e) > 0 and e.crew <= 0;
    }

    /// Counted by the unit counts: finished (not a station still being
    /// built), on `team` (< 0: any; a colonised planet is its colonists'),
    /// of ODF `odf` (null: any). As in the original (CountUnits 0x4538f0)
    /// a named ODF matches whatever its class is: missions count research
    /// pods this way ("fedpod5" in a2_fed04).
    fn counts(e: *const Entity, team: i32, odf: ?[]const u8) bool {
        if (!e.alive or e.construction < 1) return false;
        if (team >= 0 and World.ownerTeam(e) != team) return false;
        if (odf) |o| return std.ascii.eqlIgnoreCase(stemOf(e.odf), stemOf(o));
        return isUnit(e) or (e.object_type != null and e.object_type.?.research_pod);
    }

    pub fn countUnits(self: *Game, team: i32, odf: ?[]const u8) u32 {
        var n: u32 = 0;
        for (self.world.entities.items) |*e| n += @intFromBool(counts(e, team, odf));
        return n;
    }

    fn isUnit(e: *const Entity) bool {
        const t = e.object_type orelse return true;
        return t.kind == .ship or types.isStation(t.kind);
    }

    pub fn countStations(self: *Game, team: i32) u32 {
        var n: u32 = 0;
        for (self.world.entities.items) |*e| {
            const t = e.object_type orelse continue;
            n += @intFromBool(counts(e, team, null) and types.isStation(t.kind));
        }
        return n;
    }

    pub fn countCapitalShips(self: *Game, team: i32) u32 {
        var n: u32 = 0;
        for (self.world.entities.items) |*e| {
            const t = e.object_type orelse continue;
            const capital = t.kind == .ship and switch (t.ship_type) {
                'A', 'B', 'C', 'D', 'F' => true,
                else => false,
            };
            n += @intFromBool(counts(e, team, null) and capital);
        }
        return n;
    }

    /// Runs interface method `name`; null if it is not implemented here.
    /// Arguments are the raw 32-bit stack words; floats come back as bits.
    pub fn call(self: *Game, name: []const u8, args: [*]const u32) ?u32 {
        const eql = std.mem.eql;
        const h = args[0];
        const int: i32 = @bitCast(args[0]);
        if (eql(u8, name, "GetHandle")) return self.handleOf(str(args[0]) orelse return 0);
        if (eql(u8, name, "Exists") or eql(u8, name, "IsAlive")) return @intFromBool(self.entity(h) != null);
        if (eql(u8, name, "DoesNotExist")) return @intFromBool(self.entity(h) == null);
        // 0x454bb0: the object is still there, but blowing up (GameObject
        // +0x113, which also ends IsAlive). Ours is dead at once when
        // destroyed, so from then on for as long as its death lasts. An
        // object a script just removes never explodes.
        if (eql(u8, name, "IsExploding")) {
            const e = self.world.get(h) orelse return 0;
            return @intFromBool(!e.alive and e.destroyed_tick > 0 and self.world.tick - e.destroyed_tick <= sim.dying_max_ticks);
        }
        if (eql(u8, name, "IsDerelict")) return @intFromBool(if (self.entity(h)) |e| isDerelict(e) else false);
        if (eql(u8, name, "IsCompromised")) {
            const e = self.entity(h) orelse return 1;
            return @intFromBool(isDerelict(e) or World.ownerTeam(e) != @as(i32, @bitCast(args[1])));
        }
        // A colonised planet's team is its colonists' (the original sets the
        // planet's team when it is colonised; we keep it in colonized_by).
        if (eql(u8, name, "GetRealTeam")) return @bitCast(if (self.entity(h)) |e| World.ownerTeam(e) else 0);
        // Trading: latinum `team`'s cargo ships delivered to `partner`'s
        // trading stations (Team::RegisterLatinumTrade).
        if (eql(u8, name, "GetLatinumTraded")) {
            const team: i32 = @bitCast(args[0]);
            const partner: i32 = @bitCast(args[1]);
            const n = economy.max_teams;
            if (team < 0 or team >= n or partner < 0 or partner >= n) return @bitCast(@as(f32, 0));
            return @bitCast(self.world.traded[@intCast(team)][@intCast(partner)][@backingInt(sim.TradeCargo.latinum)]);
        }
        if (eql(u8, name, "ShowTradesTo")) {
            self.presentation.trade_team = @bitCast(args[0]);
            return 0;
        }
        // Whether the computer Ferengi trade on their own (AIFerengi):
        // no computer Ferengi trading yet, so nothing to switch.
        if (eql(u8, name, "FerengiCanTrade")) {
            self.world.ferengi.can_trade = args[0] & 0xff != 0;
            return 0;
        }
        // Whether the Ferengi scavengers steal derelicts (AIFerengi::
        // CanSteal).
        if (eql(u8, name, "FerengiCanSteal")) {
            self.world.ferengi.can_steal = args[0] != 0;
            return 0;
        }
        if (eql(u8, name, "SetRealTeam")) {
            if (self.entity(h)) |e| {
                e.team = @bitCast(args[1]);
                sim.World.classShields(e);
            }
            return 0;
        }
        if (eql(u8, name, "GetPerceivedTeam")) return @bitCast(if (self.entity(h)) |e| self.perceivedTeam(e) else 0);
        if (eql(u8, name, "SetPerceivedTeam")) {
            if (self.entity(h) != null) if (self.extraOf(h)) |x| {
                x.perceived_team = @bitCast(args[1]);
            };
            return 0;
        }
        if (eql(u8, name, "SetRace")) {
            if (self.entity(h) != null) if (self.extraOf(h)) |x| {
                x.race = self.intern(str(args[1]) orelse "") catch return 0;
            };
            return 0;
        }
        if (eql(u8, name, "IsRace")) {
            const e = self.entity(h) orelse return 0;
            return @intFromBool(std.ascii.eqlIgnoreCase(self.race(e), str(args[1]) orelse ""));
        }
        if (eql(u8, name, "GetCrew")) return @bitCast(if (self.entity(h)) |e| e.crew else 0);
        if (eql(u8, name, "SetCrew")) {
            if (self.entity(h)) |e| e.crew = @bitCast(args[1]);
            return 0;
        }
        if (eql(u8, name, "GetPlanetCivPop")) return @bitCast(if (self.extra.get(h)) |x| x.civ_pop else 0);
        if (eql(u8, name, "SetPlanetCivPop")) {
            if (self.entity(h) != null) if (self.extraOf(h)) |x| {
                x.civ_pop = @bitCast(args[1]);
            };
            return 0;
        }
        if (eql(u8, name, "CountUnits")) return self.countUnits(int, str(args[1]));
        if (eql(u8, name, "CountVisibleUnits")) {
            // (viewer team (< 0: any), team, by perceived team, odf)
            const viewer = int;
            const team: i32 = @bitCast(args[1]);
            const perceived = args[2] & 0xff != 0;
            const odf = str(args[3]);
            var n: u32 = 0;
            for (self.world.entities.items) |*e| {
                if (!counts(e, team, odf)) continue;
                if (perceived and team >= 0 and self.perceivedTeam(e) != team) continue;
                // GameObject +0x8: the team's own sight, as IsVisibleToTeam.
                if (viewer >= 0 and !e.seenByOwn(viewer)) continue;
                n += 1;
            }
            return n;
        }
        if (eql(u8, name, "CountStations")) return self.countStations(int);
        if (eql(u8, name, "AllStationsDestroyed")) return @intFromBool(self.countStations(int) == 0);
        if (eql(u8, name, "AllCapitalShipsDestroyed")) return @intFromBool(self.countCapitalShips(int) == 0);
        if (eql(u8, name, "CountCapitalShips")) return self.countCapitalShips(int);
        if (self.call2(name, args)) |r| return r;
        if (self.resourceCall(name, args)) |r| return r;
        if (eql(u8, name, "SetRelation")) {
            self.setRelation(int, @bitCast(args[1]), args[2]);
            return 0;
        }
        // DisableSensors(h, on) etc.: the game's Craft::PermanentDisable*.
        inline for (.{ .{ "DisableEngines", sim.types.Subsystem.engines }, .{ "DisableLifeSupport", sim.types.Subsystem.life_support }, .{ "DisableWeapons", sim.types.Subsystem.weapons }, .{ "DisableShieldGenerator", sim.types.Subsystem.shield_generator }, .{ "DisableSensors", sim.types.Subsystem.sensors } }) |d| {
            if (eql(u8, name, d[0])) {
                const e = self.entity(h) orelse return 0;
                const bit = @as(u8, 1) << @intCast(@backingInt(d[1]));
                if (args[1] & 0xff != 0) {
                    e.switched_off |= bit;
                    if (d[1] == .shield_generator) e.shields = 0;
                } else e.switched_off &= ~bit;
                return 0;
            }
        }
        if (eql(u8, name, "AllowAsTarget")) {
            // (h, team, allow)
            const e = self.entity(h) orelse return 0;
            const team: i32 = @bitCast(args[1]);
            if (team < 0 or team >= 16) return 0;
            const bit = @as(u16, 1) << @intCast(team);
            if (args[2] & 0xff != 0) e.untargetable_by &= ~bit else e.untargetable_by |= bit;
            return 0;
        }
        if (eql(u8, name, "SetGreenAlert") or eql(u8, name, "SetRedAlert")) {
            if (self.entity(h) != null) self.world.setAlert(h, if (name[3] == 'G') .green else .red);
            return 0;
        }
        if (eql(u8, name, "CraftCanRepair")) {
            if (self.entity(h)) |e| e.can_self_repair = args[1] & 0xff != 0;
            return 0;
        }
        if (eql(u8, name, "CraftCanRecrew")) {
            if (self.entity(h)) |e| {
                e.can_recrew = args[1] & 0xff != 0;
                if (!e.can_recrew) e.recrewing = false;
            }
            return 0;
        }
        if (eql(u8, name, "SetAngularVelocity")) {
            // (h, const Vector3 &): radians a second about each axis.
            if (self.entity(h)) |e| e.spin = space.ptr(*align(1) const [3]f32, args[1])[1];
            return 0;
        }
        // Damage*(h, amount): an STDamage at one system.
        inline for (.{ .{ "DamageEngines", sim.types.Subsystem.engines }, .{ "DamageLifeSupport", sim.types.Subsystem.life_support }, .{ "DamageWeapons", sim.types.Subsystem.weapons }, .{ "DamageShieldGenerator", sim.types.Subsystem.shield_generator }, .{ "DamageSensors", sim.types.Subsystem.sensors } }) |d| {
            if (eql(u8, name, d[0])) {
                self.world.damageSystem(h, d[1], @bitCast(args[1]));
                return 0;
            }
        }
        if (eql(u8, name, "DestroyCritical")) {
            // The critical damage type destroys the craft outright (borg01
            // clears CraftCannotDie just before).
            if (self.entity(h)) |e| if (!e.cannot_die) self.world.destroy(e);
            return 0;
        }
        if (eql(u8, name, "SetMaxShields")) {
            // Both the maximum and the current shields.
            if (self.entity(h)) |e| {
                e.shields = @bitCast(args[1]);
                e.max_shields = e.shields;
            }
            return 0;
        }
        if (eql(u8, name, "SetSpecialEnergy")) {
            if (self.entity(h)) |e| e.special_energy = @bitCast(args[1]);
            return 0;
        }
        if (eql(u8, name, "ResetImpulseSpeed")) {
            if (self.entity(h)) |e| e.impulse_speed = 0;
            return 0;
        }
        if (eql(u8, name, "SetName")) {
            if (self.entity(h)) |e| e.name = self.intern(str(args[1]) orelse return 0) catch return 0;
            return 0;
        }
        if (eql(u8, name, "HideObject")) {
            if (self.entity(h)) |e| e.hidden = args[1] & 0xff != 0;
            return 0;
        }
        if (eql(u8, name, "AllowWarp")) {
            const old: u32 = @intFromBool(self.world.allow_warp);
            self.world.allow_warp = args[0] != 0;
            return old;
        }
        if (eql(u8, name, "GetAllyStationAttacks")) {
            // (owner, by)
            const n = economy.max_teams;
            const o: i32 = @bitCast(args[0]);
            const b: i32 = @bitCast(args[1]);
            if (o < 0 or o >= n or b < 0 or b >= n) return 0;
            return self.world.station_attacks[@intCast(o)][@intCast(b)];
        }
        if (eql(u8, name, "Special_Attack")) {
            // (h, target, weapon ODF): fire that special weapon at target.
            const e = self.entity(h) orelse return 0;
            const weapon = str(args[2]) orelse return 0;
            for (e.specials(), 0..) |sp, i| if (std.ascii.eqlIgnoreCase(sp.odf, weapon)) {
                self.world.useSpecial(h, i, args[1]) catch {};
                return 0;
            };
            return 0;
        }
        if (eql(u8, name, "SetCommandWhatWhoVO") or eql(u8, name, "SetCommandWhatWhoParamVO")) {
            // (h, AiCommand, who, [param,] vo): nothing unless both are
            // ships.
            if (self.entity(h) == null or self.entity(args[2]) == null) return 0;
            self.aiCommand(h, args[1], args[2]);
            return 0;
        }
        if (eql(u8, name, "SetCommandMoveAutonomyLow")) {
            if (self.entity(h) != null) self.aiCommand(h, 49, 0);
            return 0;
        }
        if (eql(u8, name, "CommandAllShips")) {
            // (AiCommand, team (-1: any), odf (null: any), ships only, ?)
            const team: i32 = @bitCast(args[1]);
            const odf = str(args[2]);
            var ids: std.ArrayList(u32) = .empty;
            defer ids.deinit(self.gpa);
            for (self.world.entities.items) |*e| {
                if (!e.alive or !isUnit(e)) continue;
                if (args[3] & 0xff != 0 and !e.movement.canMove()) continue;
                if (team != -1 and e.team != team) continue;
                if (odf) |o| if (!std.ascii.eqlIgnoreCase(stemOf(e.odf), stemOf(o))) continue;
                ids.append(self.gpa, e.id) catch return 0;
            }
            for (ids.items) |id| self.aiCommand(id, args[0], 0);
            return 0;
        }
        if (eql(u8, name, "IsCargoShipReadyToLoad") or eql(u8, name, "IsCargoShipFullAndReadyToSend")) {
            // A cargo ship on a trade run, empty (waiting to load) or
            // loaded (on its way out).
            const e = self.entity(h) orelse return 0;
            if (e.trade_leg == .off) return 0;
            return @intFromBool(if (name[11] == 'R') e.trade_amount == 0 else e.trade_leg == .to_goal and e.trade_amount > 0);
        }
        if (eql(u8, name, "DisableChat")) {
            self.presentation.chat_disabled = args[0] & 0xff != 0;
            return 0;
        }
        if (eql(u8, name, "SetCameraZoom")) {
            self.presentation.camera_zoom = @bitCast(args[0]);
            return 0;
        }
        if (eql(u8, name, "ClearShroud")) {
            self.presentation.clear_shroud = true;
            return 0;
        }
        // GameObject::SetBillboardEffect keeps the first effect until
        // RemoveBillboardEffect. AddTransporterEffect always asks for the
        // "ftransport" sprite, whatever the race.
        if (eql(u8, name, "AddTransporterEffect") or eql(u8, name, "AddBillboardEffect")) {
            const e = self.entity(h) orelse return 0;
            if (e.billboard.len > 0) return 0;
            e.billboard = if (name[3] == 'T') "ftransport" else self.intern(str(args[1]) orelse return 0) catch return 0;
            return 0;
        }
        if (eql(u8, name, "RemoveBillboardEffect")) {
            if (self.entity(h)) |e| e.billboard = "";
            return 0;
        }
        if (eql(u8, name, "IsMoviePlaying")) return 0;
        if (eql(u8, name, "Colonize")) {
            // (ship, planet): SetCommand(COLONIZE).
            self.world.orderColonize(h, args[1]);
            return 0;
        }
        if (eql(u8, name, "ButItCanBeDerelicted")) {
            if (self.entity(h)) |e| e.derelictable = args[1] & 0xff != 0;
            return 0;
        }
        if (eql(u8, name, "SetCanBeDecommissioned")) {
            if (self.entity(h)) |e| e.can_decommission = args[1] & 0xff != 0;
            return 0;
        }
        if (eql(u8, name, "SetForceOntoMap")) {
            if (self.entity(h)) |e| e.force_onto_map = args[1] & 0xff != 0;
            return 0;
        }
        if (eql(u8, name, "MuteSounds")) {
            self.presentation.sound_scale = std.math.clamp(@as(f32, @bitCast(args[0])), 0, 1);
            return 0;
        }
        if (eql(u8, name, "DisableSave") or eql(u8, name, "EnableSave")) {
            self.presentation.save_enabled = name[0] == 'E';
            return 0;
        }
        if (eql(u8, name, "Starfield_Load_New_Background_Geometry")) {
            // (background, starfield ODF): 0x4581e0.
            self.presentation.background = self.intern(str(args[0]) orelse return 0) catch return 0;
            self.presentation.starfield = self.intern(str(args[1]) orelse return 0) catch return 0;
            return 0;
        }
        if (eql(u8, name, "Starfield_Load_Background_Geometry")) {
            self.presentation.background = self.intern(str(args[0]) orelse return 0) catch return 0;
            return 0;
        }
        if (eql(u8, name, "PlayCinematicMovie")) {
            // (script, file, ?, no_wait): the host times it and holds the
            // script; the viewer plays it.
            self.presentation.movie = self.intern(str(args[1]) orelse return 0) catch return 0;
            return 0;
        }
        // The movement switches (0x454c80..0x454ca0): ObstacleAvoidance sets
        // g_avoid_objects, which nothing reads; CollisionPrevention sets
        // g_preventionOn (Craft::Prevent_Collisions); PathPlanning sets
        // USE_PATH_PLANNING (Path_Planner::Plan_A_Path).
        if (eql(u8, name, "PathPlanning")) {
            self.world.path_planning = args[0] & 0xff != 0;
            return 0;
        }
        if (eql(u8, name, "CollisionPrevention")) {
            self.world.collision_prevention = args[0] & 0xff != 0;
            return 0;
        }
        // The Admiral's Log's ship records (DebriefingData).
        if (eql(u8, name, "AddToAdLog")) {
            self.world.addToLog(h);
            return 0;
        }
        if (eql(u8, name, "RemoveFromAdLog")) {
            self.world.removeFromLog(h);
            return 0;
        }
        if (eql(u8, name, "SetSpecialForcesFlag")) {
            const e = self.entity(h) orelse return 0;
            // 0x452320: the handle back (0 for a non-craft).
            e.special_forces = args[1] & 0xff != 0;
            return h;
        }
        if (eql(u8, name, "EnableWormholeTravel")) {
            // (team, bool), 0x452300: the AI team's wormhole flag (+0xa);
            // here whether the team's ships route through wormholes.
            const team: i32 = @bitCast(args[0]);
            if (team >= 0 and team < economy.max_teams) self.world.wormhole_travel[@intCast(team)] = args[1] & 0xff != 0;
            return 0;
        }
        if (eql(u8, name, "SetClippingDistance")) {
            const d: f32 = @bitCast(args[0]);
            self.presentation.far_clip = if (d > 0) d else null;
            return 0;
        }
        // Engine switches with nothing to change in our simulation yet:
        // obstacle avoidance (nothing reads it in the game either), the
        // cutscene camera's constant speed, culling distance, several
        // special weapons firing at once, save/load registration (we do
        // need not: saves hold the whole script), GridVisible (an empty
        // function in the game), StopMovie (the host handles it), and
        // the computer players' strategy cycle (AI::ResetStrategyCycle),
        // wormhole use (AI team +0xa) and distress-call range (AI team
        // +0x10): our AI has none of these yet.
        inline for (.{ "ObstacleAvoidance", "AllowMultipleSpecialWeaponFire", "AddToLoad", "AddToSave", "GridVisible", "StopMovie", "ResetStrategyCycle", "SetTeamDistressCallRange" }) |n| {
            if (eql(u8, name, n)) return 0;
        }
        if (eql(u8, name, "EnableTeam")) {
            const team: i32 = @bitCast(args[0]);
            if (team >= 0 and team < economy.max_teams) self.world.ai_team_paused[@intCast(team)] = false;
            // A team woken while all are paused: pause the others instead.
            if (self.world.ai_paused) {
                self.world.ai_paused = false;
                for (&self.world.ai_team_paused, 0..) |*p, t| p.* = t != @as(usize, @intCast(@max(team, 0)));
            }
            return 0;
        }
        if (eql(u8, name, "DisableAllAITeams") or eql(u8, name, "EnableAllAITeams")) {
            self.world.ai_team_paused = @splat(false);
            self.world.ai_paused = name[0] == 'D';
            return 0;
        }
        if (eql(u8, name, "AI_Team_Load_AIP")) {
            // (team, file): the team's computer player follows the plan.
            if (int <= 0 or int >= economy.max_teams) return 0;
            const t: usize = @intCast(int);
            const a = self.text_arena.allocator();
            if (self.assets) |x| if (x.aip(a, str(args[1]) orelse "")) |src| {
                if (aip.parse(a, src)) |plan| self.plans[t].merge(a, plan) catch {} else |_| {}
            };
            if (self.world.ai[t] == null) self.world.setComputer(t, .{});
            self.world.ai[t].?.plan = &self.plans[t];
            return 0;
        }
        if (eql(u8, name, "GetNearestObjectNearPosition")) {
            // (const Vector3 &, radius, team, odf, ?, ?, handle to skip)
            const at = space.ptr(*align(1) const [3]f32, args[0]);
            return self.nearestNear(at.*, @bitCast(args[1]), @bitCast(args[2]), str(args[3]), args[6]);
        }
        if (eql(u8, name, "CountUnitsNearObject")) return self.countNear(h, @bitCast(args[1]), @bitCast(args[2]), str(args[3]));
        if (eql(u8, name, "RemoveObject")) {
            if (self.entity(h)) |e| e.alive = false;
            return 0;
        }
        if (eql(u8, name, "DisableTeam")) {
            // AI::DisableTeam: the team's computer player stops.
            if (int >= 0 and int < economy.max_teams) self.world.ai_team_paused[@intCast(int)] = true;
            return 0;
        }
        if (eql(u8, name, "RemoveAllObjects")) {
            // 0x4557a0: every object but the lights (class `dlight`).
            for (self.world.entities.items) |*e| if (e.alive and !std.ascii.eqlIgnoreCase(stemOf(e.odf), "dlight")) {
                e.alive = false;
            };
            return 0;
        }
        if (eql(u8, name, "RemoveAllCraft")) {
            // (keep_starbases is false, team; -1: any) 0x455800: every
            // craft of the team goes, starbases (`is_starbase`) only with
            // the flag set; planets are neutralised instead.
            const with_starbases = args[0] & 0xff != 0;
            const team: i32 = @bitCast(args[1]);
            for (self.world.entities.items) |*e| {
                if (!e.alive) continue;
                const t = e.object_type orelse continue;
                if (t.kind != .planet and !isUnit(e)) continue;
                if (team != -1 and World.ownerTeam(e) != team) continue;
                if (t.kind == .starbase and !with_starbases) continue;
                if (t.kind == .planet) {
                    e.colonized_by = 0;
                    e.population = 0;
                    e.team = 0;
                    sim.World.classShields(e);
                } else e.alive = false;
            }
            return 0;
        }
        if (eql(u8, name, "SetWormholeDeleteOnTransport")) {
            // (wormhole, on) 0x454e30: craft that go through are removed
            // instead of coming out (Wormhole::TransportCraft).
            if (self.entity(h)) |e| if (e.object_type) |t| if (t.kind == .wormhole) {
                e.wormhole_delete = args[1] & 0xff != 0;
            };
            return 0;
        }
        if (eql(u8, name, "GetImpulseSpeed")) {
            // A craft's top impulse speed (its movement class +0x8).
            const e = self.entity(h) orelse return @bitCast(@as(f32, 0));
            return @bitCast(if (isUnit(e)) e.movement.max_speed else @as(f32, 0));
        }
        if (eql(u8, name, "GetNearestShipyard")) {
            // (object, team, ?) 0x453030 -> Shipyard::GetClosestShipyard.
            const e = self.entity(h) orelse return 0;
            const team: i32 = @bitCast(args[1]);
            var best: u32 = 0;
            var best_d: f32 = std.math.inf(f32);
            for (self.world.entities.items) |*o| {
                if (!o.alive or o.construction < 1) continue;
                const t = o.object_type orelse continue;
                if (t.kind != .shipyard) continue;
                if (team != -1 and o.team != team) continue;
                const d = distance(e.position, o.position);
                if (d < best_d) {
                    best_d = d;
                    best = o.id;
                }
            }
            return best;
        }
        if (eql(u8, name, "AttackMainEnemyBase")) {
            // (craft, ?) 0x4533a0: sent at its team's main enemy base.
            const e = self.entity(h) orelse return 0;
            if (self.enemyBase(e.team)) |at| if (e.movement.canMove()) self.world.order(h, at);
            return 0;
        }
        if (eql(u8, name, "LoadCargoShip")) {
            // (freighter, resource) CargoShip::FillErUp: full of it.
            const e = self.entity(h) orelse return 0;
            const t = e.object_type orelse return 0;
            const miner = t.miner orelse return 0;
            const k: usize = @min(args[1], 3);
            if (miner.capacity[k] <= 0) return 0;
            e.cargo_kind = @fromBackingInt(@intCast(k));
            e.cargo = miner.capacity[k];
            return 0;
        }
        if (eql(u8, name, "SetCommandWhatWhoWhereVO")) {
            // (craft, AiCommand, odf, Vector3 where, vo): GameObject::
            // SetCommand with a class and a place. Ours: build that class
            // there when given one, else go there.
            const e = self.entity(h) orelse return 0;
            const at = [3]f32{ @bitCast(args[3]), @bitCast(args[4]), @bitCast(args[5]) };
            if (str(args[2])) |odf| if (odf.len > 0) if (self.table) |tb| {
                self.world.orderConstruct(tb, h, stemOf(odf), at) catch {};
                return 0;
            };
            if (e.movement.canMove()) self.world.order(h, at);
            return 0;
        }
        if (eql(u8, name, "LinkWormholes")) {
            self.world.linkWormholes(h, args[1]);
            return 0;
        }
        if (eql(u8, name, "SetWormholeTeam")) {
            // (wormhole, team)
            self.world.setWormholeTeam(h, @bitCast(args[1]));
            return 0;
        }
        if (eql(u8, name, "StuffIntoWormhole")) {
            // (wormhole, ship), 0x454d70: the ship comes out of it.
            self.world.stuffIntoWormhole(args[1], h);
            return 0;
        }
        if (eql(u8, name, "Stop")) {
            if (self.entity(h)) |e| {
                self.world.clearGoal(e);
                e.attack = null;
                e.attack_ordered = false;
                // It holds where it stops, not where it was posted before.
                e.post = null;
            }
            return 0;
        }
        if (eql(u8, name, "Mine")) {
            self.world.orderMine(h, if (args[1] != 0) args[1] else null);
            return 0;
        }
        if (eql(u8, name, "SetImpulseSpeed")) {
            // The ship's impulse speed until ResetImpulseSpeed.
            if (self.entity(h)) |e| e.impulse_speed = @bitCast(args[1]);
            return 0;
        }
        return null;
    }

    fn distance(a: [3]f32, b: [3]f32) f32 {
        const d = [3]f32{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
        return @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
    }

    fn crafts(self: *Game, from: usize) u32 {
        var i = from;
        while (i < self.world.entities.items.len) : (i += 1) {
            const e = &self.world.entities.items[i];
            if (e.alive and e.object_type != null and e.object_type.?.kind == .ship) {
                self.craft_cursor = i + 1;
                return e.id;
            }
        }
        self.craft_cursor = i;
        return 0;
    }

    /// Seconds an audio file lasts (null: unknown).
    pub fn movieSeconds(self: *Game, file: []const u8) ?f32 {
        return (self.assets orelse return null).movieSeconds(file);
    }

    pub fn soundSeconds(self: *Game, file: []const u8) ?f32 {
        return (self.assets orelse return null).soundSeconds(file);
    }

    fn text(self: *Game, key: []const u8) []const u8 {
        const t = if (self.assets) |a| a.strings.get(key) else key;
        return self.intern(t) catch key;
    }

    /// An anchor for a cutscene: a path name or an object handle.
    fn anchor(self: *Game, kind: u8, word: u32) ?Anchor {
        return switch (kind) {
            'P' => .{ .path = self.path(str(word) orelse return null) orelse return null },
            'H' => if (self.entity(word) != null) .{ .object = word } else null,
            else => null,
        };
    }

    /// `CineractiveShot` overloads: the parameter letters of the mangled
    /// name, read as (eye: path or object, then speed / target). The
    /// first path or object is the eye, the next one the target, the
    /// first float the speed.
    fn cineractiveShot(self: *Game, symbol: []const u8, args: [*]const u32) void {
        const at = std.mem.indexOf(u8, symbol, "@@UAEX") orelse return;
        const params = symbol[at + 6 ..];
        var shot: Shot = .{ .eye = .{ .point = .{ 0, 0, 0 } } };
        var have_eye = false;
        var i: usize = 0;
        var k: usize = 0;
        while (i < params.len and params[i] != '@' and params[i] != 'Z') : (k += 1) {
            var kind: u8 = params[i];
            if (std.mem.startsWith(u8, params[i..], "PAD")) {
                i += 3;
                kind = 'P';
            } else if (kind == '0') {
                i += 1;
                kind = 'P'; // back-reference to the char * type
            } else if (std.mem.startsWith(u8, params[i..], "_N")) {
                i += 2;
                kind = 'B';
            } else i += 1;
            const word = args[k];
            switch (kind) {
                'P', 'H' => if (self.anchor(kind, word)) |a| {
                    if (!have_eye) {
                        shot.eye = a;
                        have_eye = true;
                    } else if (shot.target == null) shot.target = a;
                },
                'M' => if (shot.speed == 0) {
                    shot.speed = @bitCast(word);
                },
                else => {},
            }
        }
        if (!have_eye) return;
        self.shot_serial += 1;
        shot.serial = self.shot_serial;
        self.presentation.shot = shot;
        // Every CineractiveShot clears the camera offset and its relative
        // flag (the game resets the offset track and Cineractive +0x7):
        // an offset lasts for the shot it was set in.
        self.presentation.camera_offset = .{ 0, 0, 0 };
        self.presentation.camera_offset_relative = false;
    }

    /// Methods that only show or play something (the frontend's part).
    fn presentationCall(self: *Game, name: []const u8, symbol: []const u8, args: [*]const u32) ?u32 {
        const eql = std.mem.eql;
        const p = &self.presentation;
        if (eql(u8, name, "ShowTitle") or eql(u8, name, "ShowSubtitle")) {
            // (x, y, string key, fade in); -1 = centred. With the flag the
            // text starts invisible and fades in over a second
            // (OverlayText::AddMessage).
            const id = self.next_id;
            self.next_id += 1;
            const fade_in = args[3] & 0xff != 0;
            p.texts.append(self.gpa, .{ .id = id, .subtitle = name[4] == 'S', .x = @bitCast(args[0]), .y = @bitCast(args[1]), .text = self.text(str(args[2]) orelse ""), .alpha = if (fade_in) 0 else 1 }) catch {};
            return @bitCast(id);
        }
        if (eql(u8, name, "RemoveTitle") or eql(u8, name, "RemoveSubtitle")) {
            // (id, fade out): FadeMessage, or RemoveMessage at once.
            const id: i32 = @bitCast(args[0]);
            const fade_out = args[1] & 0xff != 0;
            for (p.texts.items, 0..) |*t, i| if (t.id == id) {
                if (fade_out) t.rising = false else _ = p.texts.orderedRemove(i);
                break;
            };
            return 0;
        }
        if (eql(u8, name, "FadeIn") or eql(u8, name, "FadeOut")) {
            // (script, seconds, delay, colour flag, wait): ScreenFade.
            // A fade-out starts clear, a fade-in dark; nothing moves until
            // the delay has passed. (The flag picks one of two fade
            // colours; we always fade to black.)
            const secs: f32 = @bitCast(args[1]);
            const delay: f32 = @bitCast(args[2]);
            const out = name[4] == 'O';
            p.fade = if (out) 0 else 1;
            p.fade_target = if (out) 1 else 0;
            p.fade_rate = 1 / @max(secs, 0.001);
            p.fade_delay = if (std.math.isFinite(delay)) @max(delay, 0) else 0;
            p.fade_running = true;
            return 0;
        }
        if (eql(u8, name, "FadeRemove")) {
            p.fade = 0;
            p.fade_target = 0;
            p.fade_running = false;
            return 0;
        }
        if (eql(u8, name, "ObjectivesDisplay_Set_Text_From_File")) {
            if (self.assets) |a| if (a.objectives(self.text_arena.allocator(), str(args[0]) orelse "")) |t| {
                p.objectives = t;
            };
            return 0;
        }
        if (eql(u8, name, "MessageDisplay_Set_Text_From_File")) {
            if (self.assets) |a| if (a.objectives(self.text_arena.allocator(), str(args[0]) orelse "")) |t| {
                p.message = t;
                p.message_left = 15;
            };
            return 0;
        }
        if (eql(u8, name, "SetTeamText")) {
            p.team_text = self.text(str(args[0]) orelse "");
            return 0;
        }
        if (eql(u8, name, "MinimapMessage")) {
            // (handle, ?, seconds) or (path, point index, seconds, ?)
            const by_path = std.mem.indexOf(u8, symbol, "PADHMH") != null;
            const at = if (by_path) self.pathPoint(str(args[0]) orelse return 0, args[1]) else if (self.entity(args[0])) |e| e.position else null;
            const secs: f32 = @bitCast(args[2]);
            if (at) |pt| p.pings.append(self.gpa, .{ .at = pt, .left = if (secs > 0) secs else 5 }) catch {};
            return 0;
        }
        if (eql(u8, name, "ObjectivesDisplay_Set_Visibility")) {
            p.objectives_visible = args[0] & 0xff != 0;
            p.objectives_calls +%= 1;
            return 0;
        }
        if (eql(u8, name, "ObjectivesDisplaySetObjectiveComplete")) {
            if (args[0] < 32) {
                const bit = @as(u32, 1) << @intCast(args[0]);
                if (args[1] & 0xff != 0) p.objectives_done |= bit else p.objectives_done &= ~bit;
            }
            return 0;
        }
        if (eql(u8, name, "PlayMusic")) {
            // (script, file, ?)
            p.music = self.intern(str(args[1]) orelse return 0) catch null;
            const id = self.next_id;
            self.next_id += 1;
            return @bitCast(id);
        }
        if (eql(u8, name, "CineractiveStart")) {
            p.cineractive = true;
            // A new Cineractive (0x64b630): constant speed off.
            p.constant_speed = false;
            p.speed_mods_len = 0;
            return 0;
        }
        if (eql(u8, name, "CineractiveConstantSpeed")) {
            p.constant_speed = args[0] & 0xff != 0;
            p.setSpeedModifiers();
            return 0;
        }
        if (eql(u8, name, "CineractiveEnd")) {
            p.cineractive = false;
            p.shot = null;
            // No fade outlasts the cineractive, finished or pending: the
            // level shows when it ends, also when the player skips it
            // with a fade-out still to come (fed02). In the original the
            // fade is only drawn in the cutscene view, and stands still
            // until the next one; we drop it, and let a script waiting
            // for it go.
            p.fade = 0;
            p.fade_target = 0;
            p.fade_delay = 0;
            p.fade_running = false;
            return 0;
        }
        if (eql(u8, name, "CineractiveShot") or eql(u8, name, "CineractiveShotTrackLeft")) {
            self.cineractiveShot(symbol, args);
            return 0;
        }
        if (eql(u8, name, "SetObjectCullingDistance")) {
            // cfgOBJECT_CULLING_DISTANCE; Restore puts the configured one
            // back (fed01's intro uses 2000).
            p.culling_distance = @bitCast(args[0]);
            return 0;
        }
        if (eql(u8, name, "RestoreObjectCullingDistance")) {
            p.culling_distance = null;
            return 0;
        }
        if (eql(u8, name, "CineractiveCameraOffset")) {
            // (x, y, z, ?) or (path, ?, ?)
            if (std.mem.indexOf(u8, symbol, "UAEXMMM") != null) {
                p.camera_offset = .{ @bitCast(args[0]), @bitCast(args[1]), @bitCast(args[2]) };
                p.camera_offset_relative = args[3] & 0xff != 0;
            }
            return 0;
        }
        if (eql(u8, name, "CenterCamera")) {
            // (handle) or (path, point index)
            p.center_on = if (std.mem.indexOf(u8, symbol, "PADH@Z") != null)
                self.pathPoint(str(args[0]) orelse return 0, args[1])
            else if (self.entity(args[0])) |e| e.position else null;
            return 0;
        }
        return null;
    }

    /// The rest of the world-backed methods (split from `call`).
    fn call2(self: *Game, name: []const u8, args: [*]const u32) ?u32 {
        const eql = std.mem.eql;
        const h = args[0];
        const f1: f32 = @bitCast(args[1]);
        const w = self.world;
        // Messages and texts: an id (the host does not show them yet).
        if (eql(u8, name, "AudioMessage")) {
            defer self.next_id += 1;
            return @bitCast(self.next_id);
        }
        if (eql(u8, name, "SucceedMission") or eql(u8, name, "FailMission")) {
            if (self.outcome == null) self.outcome = .{
                .success = name[0] == 'S',
                .at = @bitCast(args[0]),
                .text = self.intern(str(args[1]) orelse "") catch "",
            };
            return 0;
        }
        if (eql(u8, name, "UnderAttack")) {
            // Hit within the last `seconds`.
            const e = self.entity(h) orelse return 0;
            const ticks: u64 = @intFromFloat(@max(f1, 0) * 10);
            return @intFromBool(e.last_hit_tick > 0 and w.tick - e.last_hit_tick <= ticks);
        }
        // The game's per-team visibility bit: an ally's sight does not count
        // (fed02 starts allied with the trading station's team, and its
        // "the player sees the station" rule must not fire at once).
        if (eql(u8, name, "IsVisibleToTeam")) return @intFromBool(if (self.entity(h)) |e| e.seenByOwn(@bitCast(args[1])) else false);
        if (eql(u8, name, "GetNearestObjectNearMe")) {
            // (h, radius, team, odf, ?, ?)
            const e = self.entity(h) orelse return 0;
            return self.nearestNear(e.position, f1, @bitCast(args[2]), str(args[3]), h);
        }
        if (eql(u8, name, "GetNearestEnemy")) {
            const e = self.entity(h) orelse return 0;
            var best: u32 = 0;
            var best_d = f1 * f1;
            for (w.entities.items) |*o| {
                if (!o.alive or !isUnit(o) or !w.hostile(e, o)) continue;
                const dx = o.position[0] - e.position[0];
                const dz = o.position[2] - e.position[2];
                if (dx * dx + dz * dz <= best_d) {
                    best_d = dx * dx + dz * dz;
                    best = o.id;
                }
            }
            return best;
        }
        if (eql(u8, name, "CountVisibleUnitsNearObject")) {
            // (h, radius, team, ?, odf): near h and seen by h's team.
            const e = self.entity(h) orelse return 0;
            var n: u32 = 0;
            for (w.entities.items) |*o| {
                if (!counts(o, @bitCast(args[2]), str(args[4])) or !o.seenByOwn(e.team)) continue;
                const dx = o.position[0] - e.position[0];
                const dz = o.position[2] - e.position[2];
                n += @intFromBool(dx * dx + dz * dz <= f1 * f1);
            }
            return n;
        }
        if (eql(u8, name, "GetFirstCraft")) return self.crafts(0);
        if (eql(u8, name, "GetNextCraft")) return self.crafts(self.craft_cursor);
        if (eql(u8, name, "GetCurrentHealth")) return @bitCast(if (self.entity(h)) |e| e.health else 0);
        if (eql(u8, name, "GetMaxHealth")) return @bitCast(if (self.entity(h)) |e| e.maxHull() else 0);
        if (eql(u8, name, "SetCurrentHealth")) {
            if (self.entity(h)) |e| {
                const max = if (e.object_type != null) e.maxHull() else f1;
                e.health = @min(f1, max);
                if (e.health <= 0) w.destroy(e);
            }
            return 0;
        }
        if (eql(u8, name, "SetShieldPercent")) {
            // Of the craft's own maximum (0x455ed3).
            if (self.entity(h)) |e| {
                e.shields = w.maxShields(e) * std.math.clamp(f1, 0, 100) / 100;
            }
            return 0;
        }
        if (eql(u8, name, "ExplodeNow")) {
            if (self.entity(h)) |e| w.destroy(e);
            return 0;
        }
        if (eql(u8, name, "CraftCannotDie")) {
            if (self.entity(h)) |e| e.cannot_die = args[1] & 0xff != 0;
            return 0;
        }
        if (eql(u8, name, "Cloak") or eql(u8, name, "Decloak")) {
            if (self.entity(h)) |e| e.cloaked = name[0] == 'C';
            return 0;
        }
        if (eql(u8, name, "SearchAndDestroy")) {
            // Go after the nearest hostile anywhere.
            const e = self.entity(h) orelse return 0;
            var best: u32 = 0;
            var best_d: f32 = std.math.floatMax(f32);
            for (w.entities.items) |*o| {
                if (!o.alive or !isUnit(o) or !w.hostile(e, o)) continue;
                const d = distance(o.position, e.position);
                if (d < best_d) {
                    best_d = d;
                    best = o.id;
                }
            }
            if (best != 0) w.orderAttack(h, best);
            return 0;
        }
        if (eql(u8, name, "TeamKamikaze") or eql(u8, name, "TeamAttackAll")) {
            // Every unit of the team goes after the nearest hostile.
            const t: i32 = @bitCast(args[0]);
            for (w.entities.items) |*e| if (e.alive and e.team == t and e.movement.canMove()) {
                var a = [_]u32{e.id};
                _ = self.call2("SearchAndDestroy", &a);
            };
            return 0;
        }
        if (eql(u8, name, "IsOdf")) return @intFromBool(if (self.entity(h)) |e| std.ascii.eqlIgnoreCase(stemOf(e.odf), stemOf(str(args[1]) orelse "")) else false);
        if (eql(u8, name, "IsStation")) return @intFromBool(if (self.entity(h)) |e| (if (e.object_type) |t| types.isStation(t.kind) else false) else false);
        if (eql(u8, name, "IsShipAliveAndOffMap")) return 0;
        if (eql(u8, name, "RandomGetUnsigned")) {
            self.rng ^= self.rng << 13;
            self.rng ^= self.rng >> 17;
            self.rng ^= self.rng << 5;
            return if (h == 0) 0 else self.rng % h;
        }
        if (eql(u8, name, "AddCrew") or eql(u8, name, "SetTeamCrew")) {
            // Team crew; returns the new amount.
            const r = self.resources(@bitCast(args[0])) orelse return @bitCast(@as(f32, 0));
            r.crew = if (name[0] == 'S') f1 else @max(0, r.crew + f1);
            return @bitCast(r.crew);
        }
        if (eql(u8, name, "GetOriginalRace")) {
            const e = self.entity(h) orelse return 0;
            return self.guestString(if (e.object_type) |t| t.race else "") catch 0;
        }
        // Saved games: report success.
        if (eql(u8, name, "in") or eql(u8, name, "out")) return 1;
        return null;
    }

    /// Methods returning a Vector3 (the host passes it back by value or by
    /// reference); `args` excludes any hidden result pointer.
    pub fn vector(self: *Game, name: []const u8, symbol: []const u8, args: [*]const u32) ?[3]f32 {
        const eql = std.mem.eql;
        if (eql(u8, name, "GetLocation")) {
            // (path, point index) or (handle)
            if (std.mem.indexOf(u8, symbol, "@@PADH@Z") != null) return self.pathPoint(str(args[0]) orelse return null, args[1]);
            return (self.entity(args[0]) orelse return null).position;
        }
        if (eql(u8, name, "GetMainEnemyBaseLocation")) return self.enemyBase(@bitCast(args[0]));
        if (eql(u8, name, "GetAttackLocation")) {
            // (attacker, target) 0x453180: nothing without the attacker;
            // without a target, its radius off to the side (+x).
            const e = self.entity(args[0]) orelse return .{ 0, 0, 0 };
            const t = self.entity(args[1]) orelse return .{ e.position[0] + World.radiusOf(e), e.position[1], e.position[2] };
            return World.attackLocation(e, t);
        }
        return null;
    }

    /// Where team `t`'s main enemy base is: an enemy starbase if there is
    /// one, else any enemy station.
    fn enemyBase(self: *Game, t: i32) ?[3]f32 {
        if (t <= 0 or t >= economy.max_teams) return null;
        const ti: usize = @intCast(t);
        var station: ?[3]f32 = null;
        for (self.world.entities.items) |*e| {
            if (!e.alive or e.team <= 0 or e.team >= economy.max_teams or e.team == t) continue;
            if (self.world.allied[ti][@intCast(e.team)] or self.world.neutral[ti][@intCast(e.team)]) continue;
            const ty = e.object_type orelse continue;
            if (ty.kind == .starbase) return e.position;
            if (station == null and types.isStation(ty.kind)) station = e.position;
        }
        return station;
    }

    /// The nearest unit within `radius` of `at` on `t` (< 0: any) of
    /// `odf` (null: any), other than `exclude`; 0 if none.
    pub fn nearestNear(self: *Game, at: [3]f32, radius: f32, t: i32, odf: ?[]const u8, exclude: u32) u32 {
        var best: u32 = 0;
        var best_d = radius * radius;
        for (self.world.entities.items) |*e| {
            if (e.id == exclude or !counts(e, t, odf)) continue;
            const dx = e.position[0] - at[0];
            const dz = e.position[2] - at[2];
            const d = dx * dx + dz * dz;
            if (d <= best_d) {
                best_d = d;
                best = e.id;
            }
        }
        return best;
    }

    /// Methods whose overloads differ (told apart by the mangled symbol).
    pub fn callOverload(self: *Game, name: []const u8, symbol: []const u8, args: [*]const u32) ?u32 {
        const eql = std.mem.eql;
        if (self.presentationCall(name, symbol, args)) |r| return r;
        const h = args[0];
        // `PAD` (char *) where a handle could also be: a path name.
        const by_path = std.mem.indexOf(u8, symbol, "@@UAEXHPAD") != null or std.mem.indexOf(u8, symbol, "@@UAEHPADH0H") != null;
        if (eql(u8, name, "RecruitSpecialForces")) {
            // (odf, team, int &handle) -> bool (0x452370), or (team, int
            // &handle) (0x452460): the first unit of the team (and type)
            // that is finished and not special forces yet becomes special
            // forces (flag +0x1bc, its computer-player owner +0x230
            // cleared, so the AI leaves it alone) and its handle goes to
            // the script.
            const typed = std.mem.indexOf(u8, symbol, "@@UAE_NPADHAAH@Z") != null;
            const odf_name: ?[]const u8 = if (typed) (str(args[0]) orelse return 0) else null;
            const team: i32 = @bitCast(if (typed) args[1] else args[0]);
            const out = if (typed) args[2] else args[1];
            if (out != 0) space.ptr(*align(1) u32, out).* = 0;
            for (self.world.entities.items) |*e| {
                if (!e.alive or e.special_forces or e.team != team or !e.complete()) continue;
                if (odf_name) |n| if (!std.ascii.eqlIgnoreCase(stemOf(e.odf), stemOf(n))) continue;
                e.special_forces = true;
                if (out != 0) space.ptr(*align(1) u32, out).* = e.id;
                return 1;
            }
            return 0;
        }
        if (eql(u8, name, "Goto")) {
            // With a path the game gives the ship the whole path (AI
            // command 4 or 0x2b with the AiPath): it travels along it.
            // Its third argument picks warp (0x2b) or impulse (4), 0x4534c0.
            const warp = args[2] & 0xff != 0;
            if (by_path) {
                const p = self.path(str(args[1]) orelse return 0) orelse return 0;
                if (self.entity(h)) |e| if (e.movement.canMove()) {
                    if (self.pathType(p) == 2) self.world.orderRouteLoop(h, p.points) else self.world.orderRoute(h, p.points);
                };
            } else if (self.entity(args[1])) |t| self.goTo(h, t.position);
            if (self.entity(h)) |e| if (e.goal != null) {
                e.impulse_only = !warp;
                e.warp_ordered = warp;
            };
            return 0;
        }
        if (eql(u8, name, "Patrol")) {
            // (h, path), 0x4535d0: SetPathType(path, 2), then Goto(h, path):
            // round the path's points over and over.
            const p = self.path(str(args[1]) orelse return 0) orelse return 0;
            self.setPathType(p, 2);
            if (self.entity(h)) |e| if (e.movement.canMove()) self.world.orderRouteLoop(h, p.points);
            return 0;
        }
        if (eql(u8, name, "SetPathType")) {
            // (path, type), 0x4524f0: AiPath +0x8.
            const p = self.path(str(args[0]) orelse return 0) orelse return 0;
            self.setPathType(p, args[1]);
            return 0;
        }
        if (eql(u8, name, "Scout")) {
            // 0x452550: AI command 0x18 (CraftProcess::Scout): roam to
            // random places on the map.
            if (self.entity(h)) |e| if (e.movement.canMove()) self.world.orderScout(h);
            return 0;
        }
        if (eql(u8, name, "SetPosition")) {
            // (h, path) or (h, path, point index)
            const index: usize = if (std.mem.indexOf(u8, symbol, "PADH@Z") != null) args[2] else 0;
            const e = self.entity(h) orelse return 0;
            if (self.pathPoint(str(args[1]) orelse return 0, index)) |p| {
                e.position = p;
                e.teleported = true;
                self.world.clearGoal(e);
                // Moved by the script: its post is where it now is.
                e.post = null;
            }
            return 0;
        }
        if (eql(u8, name, "PointAt")) {
            const e = self.entity(h) orelse return 0;
            const to = if (by_path) self.pathPoint(str(args[1]) orelse return 0, 0) else if (self.entity(args[1])) |t| t.position else null;
            if (to) |p| {
                e.heading = fmath.atan2(p[0] - e.position[0], p[2] - e.position[2]);
                e.teleported = true;
            }
            return 0;
        }
        if (eql(u8, name, "GetDistance")) {
            // (int &h1, int &h2) or (int &h, path, point index)
            const a = self.entity(space.ptr(*align(1) const u32, args[0]).*) orelse return @bitCast(@as(f32, 0));
            const b = if (std.mem.indexOf(u8, symbol, "AAH0@Z") != null)
                (self.entity(space.ptr(*align(1) const u32, args[1]).*) orelse return @bitCast(@as(f32, 0))).position
            else
                self.pathPoint(str(args[1]) orelse return 0, args[2]) orelse return @bitCast(@as(f32, 0));
            return @bitCast(distance(a.position, b));
        }
        if (eql(u8, name, "Attack") or eql(u8, name, "AI_Attack")) {
            // (h, target, ?) or (h, Vector3 by value); AI_Attack(h) alone:
            // nothing to aim at.
            if (std.mem.indexOf(u8, symbol, "VVector3@@") != null) {
                self.goTo(h, .{ @bitCast(args[1]), @bitCast(args[2]), @bitCast(args[3]) });
            } else if (std.mem.indexOf(u8, symbol, "@@UAEXHHH@Z") != null) {
                self.world.orderAttack(h, args[1]);
            }
            return 0;
        }
        if (eql(u8, name, "BuildObject")) {
            const odf = str(args[0]) orelse return 0;
            const t: i32 = @bitCast(args[1]);
            // (odf, team, path, point index) or (odf, team, ?, x, y, z)
            const at = if (by_path)
                self.pathPoint(str(args[2]) orelse return 0, args[3]) orelse return 0
            else
                [3]f32{ @bitCast(args[3]), @bitCast(args[4]), @bitCast(args[5]) };
            return self.build(odf, t, at);
        }
        return null;
    }

    /// The address of a copy of `s` the scripts can read as a C string.
    fn guestString(self: *Game, s: []const u8) !u32 {
        const m = space.machine orelse {
            const z = try self.intern(s);
            return space.addr(z.ptr);
        };
        if (self.guest_strings.get(s)) |a| return a;
        const key = try self.intern(s);
        const a = try m.alloc(@intCast(s.len + 1), 16);
        const dst = try m.mem.slice(a, @intCast(s.len + 1));
        @memcpy(dst[0..s.len], s);
        dst[s.len] = 0;
        try self.guest_strings.put(self.gpa, key, a);
        return a;
    }

    /// A copy of `s` that lives as long as the game, NUL-terminated (it
    /// can be handed to the scripts as a C string).
    /// A command by the game's AiCommand number (AiCommandToName's table)
    /// with an optional target; the ones the missions send.
    fn aiCommand(self: *Game, id: u32, cmd: u32, who: u32) void {
        const w = self.world;
        switch (cmd) {
            3 => w.stop(id),
            6 => w.orderAttack(id, who),
            20 => w.orderDecommission(id),
            22 => w.orderHunt(id),
            23 => if (who != 0) w.orderGuard(id, who),
            24 => w.orderScout(id),
            38 => if (who != 0) w.orderColonize(id, who),
            27 => w.setAlert(id, .red),
            28 => w.setAlert(id, .yellow),
            29 => w.setAlert(id, .green),
            46 => w.setSpecialAutonomy(id, .none),
            47 => w.setSpecialAutonomy(id, .medium),
            48 => w.setSpecialAutonomy(id, .high),
            49 => w.setMoveAutonomy(id, .low),
            50 => w.setMoveAutonomy(id, .medium),
            51 => w.setMoveAutonomy(id, .high),
            else => std.log.debug("AiCommand {d} not supported", .{cmd}),
        }
    }

    fn intern(self: *Game, s: []const u8) ![:0]const u8 {
        for (self.strings.items) |b| if (std.mem.eql(u8, b[0 .. b.len - 1], s)) return b[0 .. b.len - 1 :0];
        const full = try self.gpa.alloc(u8, s.len + 1);
        errdefer self.gpa.free(full);
        @memcpy(full[0..s.len], s);
        full[s.len] = 0;
        try self.strings.append(self.gpa, full);
        return full[0..s.len :0];
    }
};

/// The C string at `addr` (null pointer: null).
fn stemOf(n: []const u8) []const u8 {
    return if (std.ascii.endsWithIgnoreCase(n, ".odf")) n[0 .. n.len - 4] else n;
}

fn str(addr: u32) ?[]const u8 {
    if (addr == 0) return null;
    return space.cstr(addr);
}

test "handles, teams and counts" {
    const testing = std.testing;
    // Pointers are passed as 32-bit words; only test string arguments
    // where addresses fit (32-bit hosts).
    const ship: types.ObjectType = .{ .odf = "fdestroy", .kind = .ship, .max_health = 100, .max_crew = 100, .ship_type = 'B', .race = "federation" };
    const scout: types.ObjectType = .{ .odf = "fscout", .kind = .ship, .max_health = 50, .max_crew = 50, .ship_type = 'X' };
    const base: types.ObjectType = .{ .odf = "fstarbase", .kind = .starbase, .max_health = 1000 };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const a = try w.spawn(.{ .id = 0, .odf = "fdestroy", .label = "Enterprise", .team = 1, .position = .{ 0, 0, 0 }, .heading = 0, .movement = .{}, .object_type = &ship, .health = 100, .crew = 100 });
    _ = try w.spawn(.{ .id = 0, .odf = "fscout", .label = "s", .team = 1, .position = .{ 0, 0, 0 }, .heading = 0, .movement = .{}, .object_type = &scout, .health = 50, .crew = 50 });
    _ = try w.spawn(.{ .id = 0, .odf = "fstarbase", .label = "sb", .team = 2, .position = .{ 0, 0, 0 }, .heading = 0, .movement = .{}, .object_type = &base, .health = 1000 });
    var g = Game.init(testing.allocator, &w, null, &.{});
    defer g.deinit();

    try testing.expectEqual(a, g.handleOf("enterprise"));
    try testing.expectEqual(@as(u32, 0), g.handleOf("nothing"));
    try testing.expectEqual(@as(u32, 2), g.countUnits(1, null));
    try testing.expectEqual(@as(u32, 3), g.countUnits(-1, null));
    try testing.expectEqual(@as(u32, 1), g.countUnits(-1, "FDESTROY"));
    try testing.expectEqual(@as(u32, 1), g.countCapitalShips(1));
    try testing.expectEqual(@as(u32, 1), g.countStations(2));
    try testing.expectEqual(@as(u32, 0), g.countStations(1));

    var args = [_]u32{ a, 2, 0, 0 };
    try testing.expectEqual(@as(?u32, 1), g.call("IsCompromised", &args));
    args[1] = 1;
    try testing.expectEqual(@as(?u32, 0), g.call("IsCompromised", &args));
    // Crewless: derelict, so compromised.
    args[1] = @bitCast(@as(f32, 0));
    _ = g.call("SetCrew", &args);
    try testing.expectEqual(@as(?u32, 1), g.call("IsDerelict", &args));
    args[1] = 1;
    try testing.expectEqual(@as(?u32, 1), g.call("IsCompromised", &args));
    // Perceived team is separate from the real one.
    args[1] = 3;
    _ = g.call("SetPerceivedTeam", &args);
    try testing.expectEqual(@as(?u32, 3), g.call("GetPerceivedTeam", &args));
    try testing.expectEqual(@as(?u32, 1), g.call("GetRealTeam", &args));
    try testing.expectEqual(@as(?u32, null), g.call("NoSuchMethod", &args));
}

test "a destroyed object is exploding for a while, a removed one is not" {
    const testing = std.testing;
    const portal: types.ObjectType = .{ .odf = "bportal", .kind = .ship, .max_health = 100 };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    var g = Game.init(testing.allocator, &w, null, &.{});
    defer g.deinit();
    const a = try w.spawn(.{ .id = 0, .movement = .{}, .odf = "bportal", .object_type = &portal, .label = "a", .team = 1, .position = .{ 0, 0, 0 }, .heading = 0, .health = 100 });
    const b = try w.spawn(.{ .id = 0, .movement = .{}, .odf = "bportal", .object_type = &portal, .label = "b", .team = 1, .position = .{ 900, 0, 0 }, .heading = 0, .health = 100 });
    for (0..5) |_| w.step();
    var args = [_]u32{ a, 0, 0, 0 };
    try testing.expectEqual(@as(?u32, 0), g.call("IsExploding", &args));
    w.destroy(w.get(a).?);
    try testing.expectEqual(@as(?u32, 1), g.call("IsExploding", &args));
    try testing.expectEqual(@as(?u32, 0), g.call("IsAlive", &args));
    for (0..6 * sim.tick_rate) |_| w.step();
    try testing.expectEqual(@as(?u32, 0), g.call("IsExploding", &args));
    args[0] = b;
    _ = g.call("RemoveObject", &args);
    try testing.expectEqual(@as(?u32, 0), g.call("IsExploding", &args));
}

test "a researched pod is counted, but is no station" {
    const testing = std.testing;
    // As loaded from the ODF: class label "pod", no `building` flag.
    const pod: types.ObjectType = .{ .odf = "fedpod5", .kind = .other, .max_health = 300, .research_pod = true };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    var g = Game.init(testing.allocator, &w, null, &.{});
    defer g.deinit();
    try testing.expectEqual(@as(u32, 0), g.countUnits(1, "fedpod5"));
    const id = try w.spawn(.{ .id = 0, .odf = "fedpod5", .label = "built", .team = 1, .position = .{ 0, 0, 0 }, .heading = 0, .movement = .{}, .object_type = &pod, .health = 300 });
    try testing.expectEqual(@as(u32, 1), g.countUnits(1, "fedpod5"));
    try testing.expectEqual(@as(u32, 0), g.countUnits(2, "fedpod5"));
    try testing.expectEqual(@as(u32, 1), g.countUnits(1, null));
    try testing.expectEqual(@as(u32, 1), g.countNear(id, 100, 1, "fedpod5"));
    try testing.expectEqual(@as(u32, 0), g.countStations(1));
}

test "relations, resources and orders" {
    const testing = std.testing;
    const ship: types.ObjectType = .{ .odf = "fdestroy", .kind = .ship, .max_health = 100, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const a = try w.spawn(.{ .id = 0, .odf = "fdestroy", .label = "a", .team = 1, .position = .{ 0, 0, 0 }, .heading = 0, .movement = ship.movement, .object_type = &ship, .health = 100 });
    const b = try w.spawn(.{ .id = 0, .odf = "fdestroy", .label = "b", .team = 2, .position = .{ 300, 0, 0 }, .heading = 0, .movement = ship.movement, .object_type = &ship, .health = 100 });
    const pts = [_][3]f32{ .{ 0, 0, 1000 }, .{ 500, 0, 500 } };
    const paths = [_]bzn.Path{.{ .name = "way", .points = &pts, .kind = 1, .unknown = 0.01 }};
    var g = Game.init(testing.allocator, &w, null, &paths);
    defer g.deinit();

    try testing.expect(w.hostile(w.get(a).?, w.get(b).?));
    var args = [_]u32{ 1, 2, 1, 0, 0, 0 };
    _ = g.call("SetRelation", &args);
    try testing.expect(!w.hostile(w.get(a).?, w.get(b).?));
    try testing.expect(w.hostile(w.get(b).?, w.get(a).?));
    args[2] = 2;
    _ = g.call("SetRelation", &args);
    try testing.expect(w.allied[1][2] and !w.neutral[1][2]);

    args = .{ 1, 500, 0, 0, 0, 0 };
    _ = g.call("SetDilithium", &args);
    args[1] = @bitCast(@as(i32, -800));
    _ = g.call("AddDilithium", &args);
    try testing.expectEqual(@as(?u32, 0), g.call("GetDilithium", &args));
    args[1] = 250;
    _ = g.call("AddMetal", &args);
    try testing.expectEqual(@as(f32, 250), w.teams[1].metal);

    args = .{ a, @bitCast(@as(f32, 400)), 2, 0, 0, 0 };
    try testing.expectEqual(@as(?u32, 1), g.call("CountUnitsNearObject", &args));
    args[2] = @bitCast(@as(i32, -1));
    try testing.expectEqual(@as(?u32, 2), g.call("CountUnitsNearObject", &args));

    // Goto a path (by its first point), by symbol.
    try testing.expectEqual(@as(?[3]f32, pts[1]), g.pathPoint("WAY", 1));
    g.goTo(a, g.pathPoint("way", 0).?);
    for (0..200) |_| w.step();
    const p = w.get(a).?.position;
    try testing.expect(@abs(p[2] - 1000) < 60 and @abs(p[0]) < 60);

    args = .{ 0, 0, 0, 0, 0, 0 };
    _ = g.call("DisableAllAITeams", &args);
    try testing.expect(w.ai_paused);
}

test "fleets: add ships, move them, engage" {
    const testing = std.testing;
    const gun: types.Weapon = .{ .odf = "gun", .range = 500, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 1, .speed = 1e6 } };
    const weapons = [_]types.Weapon{gun};
    const ship: types.ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .range_scan = 800, .weapons = &weapons, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const a = try w.spawn(.{ .id = 0, .odf = "s", .label = "a", .team = 2, .position = .{ 0, 0, 0 }, .heading = 0, .movement = ship.movement, .object_type = &ship, .health = 100 });
    const b = try w.spawn(.{ .id = 0, .odf = "s", .label = "b", .team = 2, .position = .{ 50, 0, 0 }, .heading = 0, .movement = ship.movement, .object_type = &ship, .health = 100 });
    const enemy = try w.spawn(.{ .id = 0, .odf = "s", .label = "e", .team = 1, .position = .{ 0, 0, 1500 }, .heading = 0, .movement = .{}, .object_type = &ship, .health = 100 });
    var g = Game.init(testing.allocator, &w, null, &.{});
    defer g.deinit();
    try g.addFleet(0x1000, "SiegeFleet");
    var args = [_]u32{ a, 0, 0 };
    _ = g.fleetCall(0x1000, "AddShip", &args);
    args[0] = b;
    _ = g.fleetCall(0x1000, "AddShip", &args);
    _ = g.fleetCall(0x1000, "AddShip", &args);
    try testing.expectEqual(@as(usize, 2), g.fleets.get(0x1000).?.ships.items.len);
    args = .{ @bitCast(@as(f32, 0)), @bitCast(@as(f32, 0)), @bitCast(@as(f32, 1000)) };
    _ = g.fleetCall(0x1000, "SetFleetDestination", &args);
    try testing.expect(w.get(a).?.goal != null);
    var engaged = false;
    for (0..300) |_| {
        w.step();
        g.update();
        if (w.get(a).?.attack == enemy) engaged = true;
    }
    try testing.expect(engaged);
    try testing.expectEqual(@as(?u32, 0x1000), g.fleetCall(0x1000, "?_GSiegeFleet", &args));
    try testing.expectEqual(@as(usize, 0), g.fleets.count());
}

test "presentation: texts, fades, shots" {
    const testing = std.testing;
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const pts = [_][3]f32{ .{ 0, 0, 0 }, .{ 300, 0, 400 } };
    const paths = [_]bzn.Path{.{ .name = "cam", .points = &pts, .kind = 1, .unknown = 0.01 }};
    var g = Game.init(testing.allocator, &w, null, &paths);
    defer g.deinit();
    const p = &g.presentation;
    // String arguments are pointers: only on 32-bit hosts.
    if (@sizeOf(usize) == 4) {
        var args = [_]u32{ @bitCast(@as(i32, -1)), 100, @intCast(@intFromPtr("KEY")), 1 };
        const id = g.callOverload("ShowTitle", "?ShowTitle@ScriptInterfaceImp@@UAEHHHPBD_N@Z", &args).?;
        try testing.expectEqualStrings("KEY", p.texts.items[0].text);
        // Fades in over a second...
        try testing.expectEqual(@as(f32, 0), p.texts.items[0].alpha);
        p.updateFade(0.5);
        try testing.expectEqual(@as(f32, 0.5), p.texts.items[0].alpha);
        p.updateFade(1);
        try testing.expectEqual(@as(f32, 1), p.texts.items[0].alpha);
        // ...and out again, then goes.
        var rm = [_]u32{ id, 1 };
        _ = g.callOverload("RemoveTitle", "?RemoveTitle@ScriptInterfaceImp@@UAEXH_N@Z", &rm);
        p.updateFade(0.75);
        try testing.expectEqual(@as(f32, 0.25), p.texts.items[0].alpha);
        p.updateFade(0.5);
        try testing.expectEqual(@as(usize, 0), p.texts.items.len);
        var shot = [_]u32{ @intCast(@intFromPtr("cam")), @bitCast(@as(f32, 0.2)), 0 };
        _ = g.callOverload("CineractiveShot", "?CineractiveShot@ScriptInterfaceImp@@UAEXPADMH@Z", &shot);
        try testing.expectEqual(@as(?f32, 5), p.shot.?.seconds());
    }
    // A fade-out outside a cutscene (the player skipped fed05's intro
    // before the script's fade timer ran out) neither runs nor shows.
    var fade = [_]u32{ 0, @bitCast(@as(f32, 2)), 0, 0, 0 };
    _ = g.callOverload("FadeOut", "?FadeOut@ScriptInterfaceImp@@UAEXPAVscript@@MMM_N@Z", &fade);
    p.update(5);
    try testing.expectEqual(@as(f32, 0), p.darkness());
    try testing.expectEqual(@as(f32, 0), p.fade);
    p.cineractive = true;
    _ = g.callOverload("FadeOut", "?FadeOut@ScriptInterfaceImp@@UAEXPAVscript@@MMM_N@Z", &fade);
    p.update(1);
    try testing.expectEqual(@as(f32, 0.5), p.fade);
    p.update(5);
    try testing.expectEqual(@as(f32, 1), p.darkness());
    // A delayed fade-out starts clear and stays clear until the delay ends.
    var later = [_]u32{ 0, @bitCast(@as(f32, 2)), @bitCast(@as(f32, 3)), 0, 0 };
    _ = g.callOverload("FadeOut", "?FadeOut@ScriptInterfaceImp@@UAEXPAVscript@@MMM_N@Z", &later);
    p.update(2);
    try testing.expectEqual(@as(f32, 0), p.fade);
    p.update(1);
    p.update(1);
    try testing.expectEqual(@as(f32, 0.5), p.fade);
    // A fade-in starts dark.
    _ = g.callOverload("FadeIn", "?FadeIn@ScriptInterfaceImp@@UAEXPAVscript@@MMM_N@Z", &fade);
    try testing.expectEqual(@as(f32, 1), p.fade);
    p.update(3);
    try testing.expect(!p.fade_running and p.fade == 0);
    const s: Shot = .{ .eye = .{ .path = &paths[0] }, .speed = 0.1 };
    try testing.expectEqual(@as(?f32, 10), s.seconds());
}

test "SucceedMission keeps the mission time to end at, and only the first outcome" {
    const testing = std.testing;
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    var g = Game.init(testing.allocator, &w, null, &.{});
    defer g.deinit();
    // a2_fed02 calls it with GetTime() when it is won at 59.3 s: the
    // mission ends then, not 59.3 s later.
    var args = [_]u32{ @bitCast(@as(f32, 59.3)), 0 };
    _ = g.call("SucceedMission", &args);
    try testing.expect(g.outcome.?.success);
    try testing.expectEqual(@as(f32, 59.3), g.outcome.?.at);
    args[0] = @bitCast(@as(f32, 10));
    _ = g.call("FailMission", &args);
    try testing.expect(g.outcome.?.success);
}

test "constant cutscene speed evens out the path's segments" {
    const testing = std.testing;
    var p: Presentation = .{};
    // Segments of 100 and 300 units: by default one segment a second each.
    const pts = [_][3]f32{ .{ 0, 0, 0 }, .{ 100, 0, 0 }, .{ 400, 0, 0 } };
    const path: bzn.Path = .{ .name = "p", .points = &pts, .kind = 1, .unknown = 0.01 };
    p.shot = .{ .eye = .{ .path = &path }, .speed = 1 };
    try testing.expectApproxEqAbs(@as(f32, 2), p.shotSeconds().?, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1.5), p.pathT(3, 1, 1.5), 1e-5);
    // Constant: the second segment takes three times as long.
    p.constant_speed = true;
    p.setSpeedModifiers();
    try testing.expectApproxEqAbs(@as(f32, 4), p.shotSeconds().?, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1.5), p.pathT(3, 1, 2.5), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 2), p.pathT(3, 1, 9), 1e-5);
    // Without a path it goes off.
    p.shot = null;
    p.setSpeedModifiers();
    try testing.expect(!p.constant_speed);
}

test "a colonised planet's real team is its colonists'" {
    const testing = std.testing;
    const planet: types.ObjectType = .{ .odf = "plregula", .kind = .planet, .max_health = 1000, .colonizable = true };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const p = try w.spawn(.{ .id = 0, .odf = "plregula", .label = "p", .team = 0, .position = .{ 0, 0, 0 }, .heading = 0, .movement = .{}, .object_type = &planet, .health = 1000 });
    var g = Game.init(testing.allocator, &w, null, &.{});
    defer g.deinit();
    var args = [_]u32{ p, 1, 0, 0 };
    try testing.expectEqual(@as(?u32, 0), g.call("GetRealTeam", &args));
    w.get(p).?.colonized_by = 1;
    try testing.expectEqual(@as(?u32, 1), g.call("GetRealTeam", &args));
    try testing.expectEqual(@as(?u32, 0), g.call("IsCompromised", &args));
}

test "RemoveAllCraft keeps starbases unless asked and neutralises planets" {
    const testing = std.testing;
    const ship: types.ObjectType = .{ .odf = "fdestroy", .kind = .ship, .max_health = 100, .max_crew = 100 };
    const base: types.ObjectType = .{ .odf = "fstarbase", .kind = .starbase, .max_health = 1000 };
    const planet: types.ObjectType = .{ .odf = "plan", .kind = .planet, .max_health = 1000 };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const s = try w.spawn(.{ .id = 0, .odf = "fdestroy", .label = "s", .team = 2, .position = .{ 0, 0, 0 }, .heading = 0, .movement = .{}, .object_type = &ship, .health = 100, .crew = 100 });
    const b = try w.spawn(.{ .id = 0, .odf = "fstarbase", .label = "b", .team = 2, .position = .{ 0, 0, 0 }, .heading = 0, .movement = .{}, .object_type = &base, .health = 1000 });
    const o = try w.spawn(.{ .id = 0, .odf = "fdestroy", .label = "o", .team = 1, .position = .{ 0, 0, 0 }, .heading = 0, .movement = .{}, .object_type = &ship, .health = 100, .crew = 100 });
    const p = try w.spawn(.{ .id = 0, .odf = "plan", .label = "p", .team = 0, .position = .{ 0, 0, 0 }, .heading = 0, .movement = .{}, .object_type = &planet, .health = 1000 });
    w.get(p).?.colonized_by = 2;
    var g = Game.init(testing.allocator, &w, null, &.{});
    defer g.deinit();
    var args = [_]u32{ 0, 2, 0, 0 };
    _ = g.call("RemoveAllCraft", &args);
    try testing.expect(!w.get(s).?.alive);
    try testing.expect(w.get(b).?.alive);
    try testing.expect(w.get(o).?.alive);
    try testing.expectEqual(@as(i32, 0), World.ownerTeam(w.get(p).?));
    args[0] = 1;
    _ = g.call("RemoveAllCraft", &args);
    try testing.expect(!w.get(b).?.alive);
}
