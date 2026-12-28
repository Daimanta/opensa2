//! The running map or mission: its State (the one instance `state`) and the types it is made of.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sokol = @import("sokol");
const sapp = sokol.app;
const armada = @import("armada");
const render = @import("render");
const math = armada.math;
const sim = armada.sim;
const AsteroidField = @import("asteroids.zig").AsteroidField;
const AsteroidFieldClass = @import("asteroids.zig").AsteroidFieldClass;
const Bee = @import("effects.zig").Bee;
const BuildingFx = @import("effects.zig").BuildingFx;
const Chunk = @import("effects.zig").Chunk;
const ChunkConfig = @import("effects.zig").ChunkConfig;
const CommStep = @import("panels.zig").CommStep;
const Death = @import("effects.zig").Death;
const Director = @import("cutscene.zig").Director;
const Hotkey = @import("input.zig").Hotkey;
const LoadJob = @import("setup.zig").LoadJob;
const MessageMark = @import("sound.zig").MessageMark;
const Minimap = @import("minimap.zig").Minimap;
const MotionFx = @import("effects.zig").MotionFx;
const NebulaLight = @import("draw.zig").NebulaLight;
const Overview = @import("camera.zig").Overview;
const Portrait = @import("cutscene.zig").Portrait;
const SavedCamera = @import("camera.zig").SavedCamera;
const SelectKind = @import("select.zig").SelectKind;
const ShieldFx = @import("effects.zig").ShieldFx;
const Spark = @import("effects.zig").Spark;
const TipKeys = @import("tooltips.zig").TipKeys;
const TrailPuff = @import("effects.zig").TrailPuff;
const WarpFlash = @import("effects.zig").WarpFlash;
const Weld = @import("effects.zig").Weld;
const audio = @import("setup.zig").audio;
const comm_resources = @import("panels.zig").comm_resources;
const damage_groups = @import("effects.zig").damage_groups;
const offset = @import("hud.zig").offset;

/// Per-ODF render data, shared by every object with that ODF.
pub const ModelEntry = struct {
    gpu: ?render.GpuModel = null,
    /// Planets turn (PlanetClass `rotationSpeed`, rad/s) and their
    /// atmosphere turns back at `relativeAtmosphereSpeed` times that;
    /// `turbulence` > 0 swirls the atmosphere's texture.
    planet: ?struct { rotation_speed: f32, atmosphere_speed: f32, turbulence: bool } = null,
    /// Sprite nodes of the model, model space; `damage` ones only show on
    /// damaged objects.
    sprite_nodes: []const armada.model.SpriteNode = &.{},
    /// Emitters of the model, model space (same `damage` rule).
    emitters: []const armada.model.EmitterNode = &.{},
    /// Explosion when destroyed (the ODF's `fireball`), and after a self
    /// destruct (`selfDestruct`, default xselfbal; Craft::Explode).
    fireball: ?*const Explosion = null,
    self_destruct: ?*const Explosion = null,
    /// Weapon hardpoints, model space (names owned).
    hardpoints: []const armada.model.Hardpoint = &.{},
    scale: f32 = 1,
    /// Animation chains (kept in `arena`) and their current matrices.
    arena: ?std.heap.ArenaAllocator = null,
    chains: []const armada.animation.Chain = &.{},
    chain_matrices: []math.Mat4 = &.{},
    /// Set for `classLabel = "asteroidfield"` (AsteroidFieldClass:
    /// minAsteroids, maxAsteroids, fieldRadius, orbitingSpeed,
    /// repelIfWithin, rotationSpeed; defaults as the stock fields).
    asteroids: ?AsteroidFieldClass = null,
    /// The model's bounding sphere (from its box), model space, unscaled.
    bound_center: [3]f32 = .{ 0, 0, 0 },
    bound_radius: f32 = 0,
    /// CPU copy of the mesh (in `arena`), model space: stations under
    /// construction place their welding sparks on its edges.
    vertices: []const armada.model.Vertex = &.{},
    indices: []const u32 = &.{},
    /// The batches of `indices` (in `arena`), in the GPU model's order:
    /// their mesh nodes, for breaking the model into chunks.
    batches: []const armada.model.Batch = &.{},
};

/// A `fireballexplode` ODF: its `dbName` SOD's sprite nodes (model space),
/// shown for `length` seconds, plus an expanding `shockwave` ring.
pub const Explosion = struct {
    sprites: render.GpuBillboards,
    /// Rough radius of the sprite cloud, to scale it to the object.
    radius: f32,
    length: f32,
    shockwave_rate: f32 = 0,
    shockwave_delay: f32 = 0,
    /// `shockwaveMinimum`: only objects with a larger radius get one.
    shockwave_minimum: f32 = 0,
    /// The shockwave ODF's `radiusFactor` (its largest radius over the
    /// object's) and `color` (0..255).
    shockwave_radius_factor: f32 = 0,
    shockwave_colour: [3]f32 = .{ 1, 0.5, 0.15 },
    /// `explSound`.
    sound: []const u8 = "",
};

pub const Placed = struct {
    model: *const ModelEntry,
    matrix: math.Mat4,
    team: [3]f32,
    /// Index into the world's entities (spawned in BZN object order).
    entity: usize,
    /// Movable: matrix follows the simulation; sprites and particles are
    /// kept in model space and drawn with the model's matrix.
    mobile: bool = false,
    local_sprites: ?render.GpuBillboards = null,
    local_particles: ?render.GpuBillboards = null,
    /// Damage fires, sparks and smoke per damage group (the model's
    /// Damage/<system> nodes), built when that group first shows.
    damage_sprites: [damage_groups]?render.GpuBillboards = @splat(null),
    damage_particles: [damage_groups]?render.GpuBillboards = @splat(null),
    damage_built: u8 = 0,

    pub fn deinitBuffers(self: *Placed) void {
        inline for (.{ "local_sprites", "local_particles" }) |f| {
            if (@field(self, f)) |*b| b.deinit(state.gpa);
            @field(self, f) = null;
        }
        for (&self.damage_sprites, &self.damage_particles) |*a, *b| {
            if (a.*) |*x| x.deinit(state.gpa);
            if (b.*) |*x| x.deinit(state.gpa);
            a.* = null;
            b.* = null;
        }
        self.damage_built = 0;
    }
};

/// Previous-tick pose, for interpolating between simulation ticks.
pub const Pose = struct { position: [3]f32, heading: f32, pitch: f32 = 0 };

/// Palette commands besides build items and specials.
pub const Order = enum {
    move,
    attack,
    stop,
    guard,
    patrol,
    scout,
    hunt,
    decommission,
    transport,
    recrew,
    rally,
    build_menu,
    orders_menu,
    alert_menu,
    formations_menu,
    ai_menu,
    back,
    alert_green,
    alert_yellow,
    alert_red,
    move_low,
    move_med,
    move_high,
    sw_none,
    sw_med,
    sw_high,
    form_loose,
    form_column,
    form_sheet,
    form_cross,
    form_x,
    form_wall,
    atk_direct,
    atk_circle,
    atk_clover,
    atk_flyby,
    repair_dock,
    mend,
    trade_menu,
    trade_dilithium,
    trade_latinum,
    trade_metal,
    trade_crew,
    trade_goods,
    cancel_last,
    /// Root-menu targeted orders (harvest.odf MINE, colonize.odf
    /// COLONIZE, capture.odf TRANSPORT_ATTACK).
    harvest,
    colonize,
    capture,
    /// superRepair.odf (GET_SUPER_REPAIR): repair, taking no other orders.
    priority_repair,
    /// Trading stations (BUY_RESOURCE, SELL_RESOURCE), the recycler
    /// (RECYCLE_METAL, RECYCLE_DILITHIUM) and cargo ships' START_TRADE /
    /// END_TRADE.
    buy_dilithium,
    buy_metal,
    sell_dilithium,
    sell_metal,
    recycle_metal,
    recycle_dilithium,
    start_trade,
    end_trade,
    unsupported,
};

/// Palette pages: the root row, then the sub-menus its menu buttons open.
pub const PaletteMenu = enum { root, orders, build, alert, formations, ai, trade };

/// Group move shapes: loose (a grid), the game's formation files (Column,
/// AssaultWall) and its built-in shapes.
pub const FormationChoice = enum { loose, column, sheet, cross, x, wall };

pub const HudButton = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    action: union(enum) { build: usize, special: usize, portrait: u32, minimap, panel, objectives, order: Order, cancel: usize, ship_filter, station_filter, inert, show_more, menu, toggle_view, idle, help, palette_mode, comm, comm_select: i32, comm_step: CommStep, comm_give: sim.GiveKind, comm_give_units },

    pub fn contains(self: HudButton, px: f32, py: f32) bool {
        return px >= self.x and py >= self.y and px < self.x + self.w and py < self.y + self.h;
    }
};

pub const MapState = struct {
    arena: std.heap.ArenaAllocator,
    /// The map's lighting: its ambient and directional lights.
    light: render.Light = .{},
    name: []const u8,
    mission: []const u8,
    object_count: usize,
    path_count: usize,
    /// Models on the map; grows as builders finish items.
    placed: std.ArrayList(Placed),
    markers: render.Lines,
    paths: render.Lines,
    sprites: render.GpuBillboards,
    particles: render.GpuBillboards,
    sky: ?render.GpuModel,
    stars: render.GpuBillboards,
    background: []const u8,
    grid: render.Lines,
    center: math.Vec3,
    radius: f32,
    world: sim.World,
    prev: std.ArrayList(Pose),
    /// Seconds of real time not yet simulated.
    accumulator: f32 = 0,
    /// Indices into `placed`.
    selection: std.ArrayList(usize) = .empty,
    /// Control groups (cOverViewImp's two cGroupMgrs, +0x14c ships and
    /// +0x1c4 stations): entity ids, ten groups each.
    groups: [2][10]std.ArrayList(u32) = @splat(@splat(.empty)),
    /// The last group selected and when (state.time), for the double
    /// press that moves the camera to it.
    last_group: ?u8 = null,
    last_group_time: f32 = 0,
    /// The last left click on an object (placed index) and when, for
    /// double clicks.
    last_click: ?usize = null,
    last_click_time: f32 = 0,
    /// Mission objectives text (objectives/<map>_*.txt), shown with O.
    objectives: []const u8 = "",
    /// Team 1's race (for the interface).
    player_race: []const u8 = "federation",
    /// Skirmish: player 1's start point (Storm3D map space).
    start: ?[3]f32 = null,
    /// Team colours (index = team), for objects built during play.
    team_rgb: [sim.economy.max_teams][3]f32 = undefined,
    /// The map's player slots (team n is slot n).
    slots: []const armada.bzn.PlayerSlot = &.{},
    /// The map's starting stardate, if it has one.
    stardate: ?f32 = null,
    /// The player's minimap colour (Team+0x14), used for chat input.
    player_map_rgb: [3]f32 = .{ 0, 1, 0 },
    /// Every team's minimap colour (the Admiral's Log's player colours).
    team_map_rgb: [sim.economy.max_teams][3]f32 = undefined,
    /// Interpolation factor between the previous and the current tick.
    alpha: f32 = 0,
    /// The map's paths (mission scripts refer to them by name).
    bzn_paths: []const armada.bzn.Path = &.{},
    /// Nebulae, for fading those behind nearer ones (`cullNebulae`);
    /// nebula k's sprites are billboard group k + 1.
    nebulae: []const NebulaCull = &.{},
    /// The asteroid fields' moving rocks (AsteroidField).
    asteroid_fields: []AsteroidField = &.{},
    /// Brightness per billboard group (index 0 unused), set each frame.
    nebula_fade: []f32 = &.{},
    /// Entity of each billboard group (group g is entry g - 1): every
    /// static object with sprites (nebulae, asteroid fields, ...), so the
    /// fog of war and cutscene culling can hide them one by one.
    group_entity: []const usize = &.{},
    /// Per entity: team 1 has seen it. Objects other than ships stay on
    /// screen where last seen (the game's Ghost), ships only while seen.
    ghosts: std.ArrayList(bool) = .empty,
};

pub const NebulaCull = struct {
    /// Its entity (for fog of war).
    entity: usize,
    position: math.Vec3,
    /// Bounding radius of its sprites.
    radius: f32,
    // Per frame:
    offset: math.Vec3 = .{ 0, 0, 0 },
    distance: f32 = 0,
    angle: f32 = 0,
    depth: f32 = 0,
    group: u16 = 0,
};

/// A campaign mission running on the loaded map: its DLLs, the bridge to
/// the world and what it shows.
pub const MissionRun = struct {
    arena: std.heap.ArenaAllocator,
    mission: armada.script.host.Mission,
    game: *armada.script.game.Game,
    assets: ?*armada.script.assets.Assets,
    /// Seconds into the current cutscene shot, and which shot.
    shot_time: f32 = 0,
    shot_serial: u32 = 0,
    /// The player's camera while a cutscene runs: the game pushes it when
    /// a cineractive starts and pops it when it ends (PresetView::
    /// PushCamera / PopCamera from Cineractive's constructor and
    /// destructor), skipped or not.
    saved_camera: ?SavedCamera = null,
    /// Last objectives visibility the script set.
    objectives_shown: bool = false,
    /// The script's objectives visibility calls handled so far.
    objectives_calls_seen: u32 = 0,
    /// Whether the objectives box has opened at the start (see
    /// openStartObjectives).
    start_objectives_done: bool = false,
    /// Tick at which the script ended the mission (SucceedMission /
    /// FailMission); the mission closes its delay later.
    outcome_tick: ?u64 = null,
};

/// The line being typed in the chat box (Enter in a mission).
pub const ChatText = struct {
    buf: [160]u8 = undefined,
    len: usize = 0,
    colour: [4]f32 = .{ 0, 1, 0, 1 },
    until: f64 = 0,
};

pub const ChatLine = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,
};

pub const State = struct {
    /// Chat box open: keys go to it (In_Game_Chat_Send_Chat).
    chat: ?ChatLine = null,
    /// ChatDisplay: event texts and messages, at most 10, each shown 5 s.
    chat_lines: [10]ChatText = undefined,
    chat_count: usize = 0,
    /// When each game event last triggered (TriggerInterval).
    event_times: std.StringHashMapUnmanaged(f64) = .empty,
    /// Minimap message marks (RadarComponent::AddMessageMark), events'
    /// `Marker`: shrinking circles at where something happened.
    marks: [16]MessageMark = undefined,
    mark_count: usize = 0,
    /// GameEvent::s_previousLocations: the last four `SaveLocation`
    /// events' places (render coordinates), newest first; Space
    /// (switch_camera_shot) visits them in turn from `event_next`.
    event_locations: [4]math.Vec3 = undefined,
    event_location_count: usize = 0,
    event_next: usize = 0,
    io: Io,
    gpa: Allocator,
    install: armada.install.Install,
    bzn_dir: Io.Dir,
    techtree_dir: ?Io.Dir = null,
    sod_dir: Io.Dir,
    sod_files: std.StringHashMapUnmanaged([]const u8) = .empty,
    textures: armada.textures.TextureIndex,
    sprite_lib: armada.sprites.Library,
    team_colours: []const armada.teamcolors.Colour = &.{},
    odfs: armada.odf.Database,
    /// Object types, shared by all maps (points into `odfs`).
    types: sim.types.Table = undefined,
    /// Model radii for the simulation's obstacles and ship sizes.
    sizes: sim.types.Sizes = undefined,
    maps: [][]const u8,
    index: usize = 0,
    renderer: render.Renderer = undefined,
    camera: render.OrbitCamera = .{},
    /// Lowercased ODF name -> model (null: none or failed).
    models: std.StringHashMapUnmanaged(?*ModelEntry) = .empty,
    /// Lowercased fireball ODF name -> explosion (null: none or failed).
    explosions: std.StringHashMapUnmanaged(?*Explosion) = .empty,
    /// Special weapon effects' particle art (`particleArt` SODs): their
    /// emitters, built on first use.
    effect_art: std.StringHashMapUnmanaged(?render.GpuBillboards) = .empty,
    map: ?MapState = null,
    error_text: [160]u8 = undefined,
    error_len: usize = 0,
    show_models: bool = true,
    // Debug overlays (P, K): off by default, the game has no such lines.
    show_paths: bool = false,
    show_markers: bool = false,
    show_sprites: bool = true,
    show_sky: bool = true,
    show_help: bool = false,
    /// Debug text (F2); the game interface is the default view.
    show_debug: bool = false,
    /// In-game interface for the player's (team 1's) race.
    hud: ?render.hud.Hud = null,
    /// A map being loaded over several frames behind the loading screen.
    loading: ?LoadJob = null,
    load_white: ?render.ui.Texture = null,
    /// Race of the loaded interface, copied: the map's own string goes
    /// away with the map.
    hud_race_buf: [32]u8 = undefined,
    hud_race: []const u8 = "",
    hud_ui: render.ui.Ui = undefined,
    /// Clickable interface regions of the last frame (window pixels).
    buttons: [64]HudButton = undefined,
    button_count: usize = 0,
    /// Special weapon waiting for a target click.
    targeting: ?usize = null,
    /// Shield flashes showing (ShieldEffect).
    shield_fx: std.ArrayList(ShieldFx) = .empty,
    /// Stations under construction (BuildingEffect): faces shown so far
    /// and the welding sparks running along newly built edges.
    building_fx: std.ArrayList(BuildingFx) = .empty,
    welds: std.ArrayList(Weld) = .empty,
    /// Construction ships' worker bees (WorkerBee / BeeColony).
    bees: std.ArrayList(Bee) = .empty,
    /// Warp jumps and wormhole exits being shown (`MotionFx`), and each
    /// entity's warp state at the last step.
    motion_fx: std.ArrayList(MotionFx) = .empty,
    /// Warp flashes ahead of ships jumping to warp (WarpSpriteEffect).
    warp_flashes: std.ArrayList(WarpFlash) = .empty,
    warp_was: std.ArrayList(bool) = .empty,
    bee_rng: std.Random.DefaultPrng = .init(0xbee),
    show_objectives: bool = false,
    /// The button panel's second row (palette, help, menu) is out
    /// (ButtonPanel +0x4c, ToggleShowMore); off at the start.
    show_more: bool = false,
    /// The comm panel (CommDisplay) is open; `comm_team` is the player it
    /// gives to (SetCurrentPlayer, 0 none yet) and `comm_amounts` the
    /// amounts set for each resource (TransferDetails, in GiveKind order).
    show_comm: bool = false,
    /// The button panel's other buttons. Toggle (CameraManager::
    /// SwapCameras) switches to the tactical camera, which turns and
    /// zooms freely around its point. Help (ToggleHelp) steps the
    /// tooltip state: 0 tooltips, verbose ones in their place after the
    /// verbose delay; 1 tooltips with the verbose ones in a frame at once;
    /// 2 none. Palette (NextPaletteMode 0x4fde90) switches the command
    /// palette between its fixed place (mode 1, placement A, above the
    /// info panel) and the popup (mode 0) at `popup_at`, where it opens
    /// at the mouse (a new selection, or X: toggle_popup). Idle
    /// (SelectNextIdleShip) remembers the last craft it picked.
    tactical: bool = false,
    /// Held camera keys (cOverViewImp::mCheckCameraZoom and
    /// mCheckCameraPan): the key holding each of zoom_factor_minus,
    /// zoom_factor_plus, camera_rotate_minus and camera_rotate_plus.
    camera_keys: [4]sapp.Keycode = @splat(.INVALID),
    tooltip_mode: u8 = 0,
    /// The game's key bindings (Input.map), for hotkeys.
    hotkeys: []const Hotkey = &.{},
    /// Tooltip string keys by ODF (and "cmd:<button>"), read once. The
    /// map, its keys and strings live in `tip_arena` (command entries share
    /// their ODF's strings), freed in one go at cleanup.
    tip_cache: std.StringHashMapUnmanaged(TipKeys) = .empty,
    tip_arena: ?std.heap.ArenaAllocator = null,
    palette_popup: bool = false,
    popup_at: [2]f32 = .{ 0, 0 },
    /// The craft each "next" pick chose last (by SelectKind).
    select_last: [std.enums.values(SelectKind).len]u32 = @splat(0),
    /// focus_next_selected: the selection entry the camera went to last.
    focus_index: usize = 0,
    comm_team: i32 = 0,
    comm_amounts: [5]i32 = .{ comm_resources[0].default, comm_resources[1].default, comm_resources[2].default, comm_resources[3].default, comm_resources[4].default },
    /// A move/attack palette button waits for its left-click target.
    pending_order: ?Order = null,
    /// The palette page shown (root until a menu button is clicked).
    palette_menu: PaletteMenu = .root,
    /// Entity and selection size the palette page belongs to.
    palette_owner: u32 = 0,
    palette_count: usize = 0,
    /// Render target of the portrait panel (made on first use).
    portrait: ?Portrait = null,
    /// The mission's cinematic movie in the portrait view
    /// (PlayCinematicMovie), the name it was opened for, and the Bink
    /// tables (from binkw32.dll; loaded on first use).
    cine_movie: ?render.movie.Movie = null,
    cine_movie_name: ?[]const u8 = null,
    bink_tables: ?*armada.bink_tables.Tables = null,
    bink_tables_tried: bool = false,
    /// The game's string table for interface texts (loaded on first use;
    /// missions use their own).
    ui_strings: ?*armada.script.assets.Assets = null,
    /// Interface element under the mouse (an id of the caller's choosing)
    /// and when the mouse came onto it, for tooltip delays.
    hover_id: u32 = 0,
    hover_since: f32 = 0,
    /// Button tints from odf/other/button.odf: normal, mouse over, active.
    button_colours: ?[3][4]f32 = null,
    /// Alt held: right-click moves at warp (the game's warp order).
    alt: bool = false,
    /// Whether the system pointer is hidden for the game's cursor.
    os_cursor_hidden: bool = false,
    /// The minimap's fog grid and filters.
    minimap: Minimap = .{},
    /// What the cinematic (bottom-right) panel films.
    director: Director = .{},
    /// The formation shapes (loaded on first use); each ship keeps its own
    /// choice (Entity.formation).
    formations: ?struct { arena: std.heap.ArenaAllocator, column: ?sim.formation.Formation, wall: ?sim.formation.Formation } = null,
    audio: ?render.audio.Audio = null,
    /// Destroyed entities already given an explosion sound.
    heard_destroyed: usize = 0,
    /// minimap: the camera follows the pointer over the minimap while
    /// the button that centres it is held (RadarComponent).
    dragging: enum { none, rotate, pan, minimap } = .none,
    /// Mouse press that has not (yet) become a drag.
    press: ?struct { button: sapp.Mousebutton, x: f32, y: f32, shift: bool, moved: bool, time: f32 = 0 } = null,
    mouse: [2]f32 = .{ 0, 0 },
    /// The mouse is over the window (edge scrolling).
    mouse_in: bool = false,
    /// Arrow keys held (scrolling the overhead camera).
    scroll_keys: struct { left: bool = false, right: bool = false, up: bool = false, down: bool = false } = .{},
    paused: bool = false,
    /// Team starting resources (RTS_CFG.h).
    starting: sim.Resources = sim.economy.default_starting,
    /// The game's overhead camera (ParabolicCamera): on a game map the
    /// camera rides a parabola over its target, `distance` = sqrt(focus x
    /// height) back and `height` up, so zooming (height) also tilts it:
    /// low and shallow close in, steep from far. RTS_CFG.h OVERVIEW_*.
    overview: Overview = .{},
    /// ART_CFG.h cfgOBJECT_CULLING_DISTANCE (the game's default 2800).
    culling_distance: f32 = 2800,
    /// ART_CFG.h's ST3D_CHUNK_* for the chunk manager.
    chunk_cfg: ChunkConfig = .{},
    /// Flying pieces of exploded crafts and burst cocoons, and the index
    /// buffers they draw from.
    chunks: std.ArrayList(Chunk) = .empty,
    chunk_rng: std.Random.DefaultPrng = .init(0xc4c4),
    /// Destroyed crafts already broken into chunks.
    chunked_destroyed: usize = 0,
    /// Crafts in their death sequence, and the explosion after it.
    deaths: std.ArrayList(Death) = .empty,
    /// Hit and death sparks (NodeParticleEffect).
    sparks: std.ArrayList(Spark) = .empty,
    spark_rng: std.Random.DefaultPrng = .init(0x5a5a),
    /// Explosions to be heard (crafts at the end of their death sequence).
    explode_sounds: std.ArrayList(struct { sound: []const u8, at: math.Vec3 }) = .empty,
    /// Each growing embryo's cocoon matrix as last drawn (entity id),
    /// where it bursts.
    cocoon_last: std.AutoHashMapUnmanaged(u32, math.Mat4) = .empty,
    /// RTS_CFG.h's difficulty coefficients for the user (EASY_DAMAGE,
    /// HARD_DAMAGE, EASY_MINING_MODIFIER, HARD_MINING_MODIFIER), read at
    /// run time; 1 (no effect) when the file lacks them.
    difficulty_cfg: DifficultyConfig = .{},
    pop_levels: PopLevels = @splat(0),
    /// RTS_CFG.h's computer player cost and build time handicaps.
    ai_handicap: sim.skirmish.AiHandicap = .{},
    /// RTS_CFG.h's damage coefficients (shield protection, facing).
    combat_cfg: sim.CombatCfg = .{},
    /// NORMAL_WEAPON_TEAM_COLOR (RTS_CFG.h): weapon flares in the owner's
    /// team colour rather than the shot's.
    weapon_team_colour: bool = false,
    /// RTS_CFG.h's cfgPLANET_CIVILIAN_RATE_MODIFIER (planet growth).
    civilian_rate: f32 = 0.2,
    /// RTS_CFG.h's cfgPLANET_DEWARP_RADIUS_MULTIPLIER and
    /// cfgBLACKHOLE_DEWARP_RADIUS_MULTIPLIER (the minimap's no-warp zones).
    path_cfg: sim.nav.PathConfig = .{},
    /// This frame's nebula glow lights (see `collectNebulaLights`).
    nebula_lights: std.ArrayList(NebulaLight) = .empty,
    /// Races' `atmosphereTint` (race ODFs), looked up once each.
    race_tints: std.StringHashMapUnmanaged([3]f32) = .empty,
    /// Last build attempt's result, shown in the HUD.
    build_message: []const u8 = "",
    /// `-Ddebug` builds: the developer switches (copied into the world
    /// every tick, so they outlive loading a game) and the last
    /// command's answer with its seconds left on screen.
    dev: sim.Dev = .{},
    dev_note: [96]u8 = undefined,
    dev_note_len: usize = 0,
    dev_note_time: f32 = 0,
    /// `-Ddebug` /perf: frame and simulation-step times, reported once a
    /// second (wall clock, nanoseconds).
    perf: bool = false,
    /// Chain matrices for one object's own animation (see entityChains).
    anim_scratch: std.ArrayList(math.Mat4) = .empty,
    perf_last_frame: i96 = 0,
    perf_window_start: i96 = 0,
    perf_frames: u32 = 0,
    perf_frame_worst: i96 = 0,
    perf_steps: u32 = 0,
    perf_step_total: i96 = 0,
    perf_step_worst: i96 = 0,
    /// Skirmish setup applied to every map loaded (null: the map as is).
    skirmish: ?sim.skirmish.Setup = null,
    /// Instant action's end on screen (GameTypeGeneral): the player is
    /// out (EVENTS_ELIMINATED shown), the end has been announced, and the
    /// overlay message (a localized text; "" none).
    eliminated: bool = false,
    game_end_shown: bool = false,
    /// The cease fire's warning and end have been announced.
    cease_fire_warned: bool = false,
    cease_fire_over: bool = false,
    game_end_text: []const u8 = "",
    /// AI/AIPs, for instant action computer players.
    aip_library: sim.aip.Library = .{},
    /// Construction ship waiting for a click on the station's site.
    placing: ?struct { builder: u32, item: []const u8 } = null,
    /// While placing: the station placement grid (refreshed every half
    /// second, as stations come and go).
    placement_grid: ?sim.placement.Grid = null,
    placement_age: f32 = 0,
    ring: render.Lines = undefined,
    /// The height post under the 3D move cursor (DrawHeightPost 0x593840):
    /// a unit vertical line, green above the grid plane, blue below; none
    /// at the grid plane itself.
    post_up: render.Lines = undefined,
    post_down: render.Lines = undefined,
    /// The 3D move cursor ("where", cOverViewImp +0xa4) and the height it
    /// keeps (+0x2d8): with Shift held (and no mouse button), moving the
    /// mouse up or down raises or lowers it on a vertical plane facing the
    /// camera; otherwise it follows the mouse on the plane at that height
    /// (cfgTACTICAL_WHERE_MODE 3; mode 2 uses the selection's mean height).
    where: ?math.Vec3 = null,
    where_height: f32 = 0,
    where_mode: i32 = 3,
    shift_held: bool = false,
    /// RTS_CFG SHIP_COMBAT_FLOOR / SHIP_COMBAT_CEILING: the map's height
    /// bounds in play.
    combat_floor: f32 = -1250,
    combat_ceiling: f32 = 1250,
    /// The same for the shallow (SKINNY_*) and deep space (DEEP_SPACE_*)
    /// map depths.
    combat_skinny: [2]f32 = .{ -400, 400 },
    combat_deep: [2]f32 = .{ -3000, 3000 },
    /// The game palette (Armada.pal), for colours given as palette
    /// indices (an ordnance's `shotColor`); read at run time.
    palette: ?[256][3]u8 = null,
    /// Colony pod trail particles, and when they were last emitted.
    pod_trail: std.ArrayList(TrailPuff) = .empty,
    pod_trail_time: f32 = 0,
    /// Selection effects: their pulse phases (by entity id) and when they
    /// were last drawn.
    select_phase: std.AutoHashMapUnmanaged(u32, f32) = .empty,
    select_time: f32 = 0,
    cross: render.Lines = undefined,
    /// Unit segments (0,0,0)-(0,0,1) in effect colours.
    beam_hit: render.Lines = undefined,
    beam_miss: render.Lines = undefined,
    torpedo: render.Lines = undefined,
    mining_beam: render.Lines = undefined,
    /// Seconds since start, for sprite animations.
    time: f32 = 0,
    anim_time: f32 = 0,
    animate: bool = true,
    initial: ?[]const u8 = null,
    without_model: usize = 0,
    /// --mission: the mission to run, and its map's file name.
    mission_stem: ?[]const u8 = null,
    mission_map: []const u8 = "",
    mission: ?*MissionRun = null,
};

pub var state: State = undefined;

pub const DifficultyConfig = struct {
    easy_damage: f32 = 1,
    hard_damage: f32 = 1,
    easy_mining: f32 = 1,
    hard_mining: f32 = 1,
};

/// What to show: the command line's choices.
/// RTS_CFG.h's civilian population of each level (cfgPOP_SPARSE,
/// _LIGHT, _MEDIUM, _HEAVY; Planet::GetPopFromLevel), read at run time;
/// 0 when missing.
pub const PopLevels = [5]f32;
