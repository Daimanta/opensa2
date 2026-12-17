//! sodview: browse every SOD model in an Armada II install.
//!
//!   sodview [--data <install>] [model]
//!
//! Mouse: left-drag rotate, right-drag (or shift-drag) pan, wheel zoom.
//! Keys:  Left/Right previous/next model, PageUp/PageDown jump 10,
//!        Home/End first/last, L cycle LOD, H hardpoints, G grid, S sprites,
//!        X Borg-assimilated skin ("<texture>_b" textures),
//!        D damage effects (fires, smoke; hidden by default, as on an
//!        undamaged ship), S sprites and particles,
//!        R reset camera, F1 help, Esc quit.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sokol = @import("sokol");
const sg = sokol.gfx;
const sapp = sokol.app;
const sglue = sokol.glue;
const sdtx = sokol.debugtext;
const armada = @import("armada");
const render = @import("render");
const math = armada.math;

const usage = "usage: sodview [--data <install>] [model name]\n";

const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    model: armada.model.Model,
    gpu: render.GpuModel,
    markers: render.Lines,
    sprites: render.GpuBillboards,
    particles: render.GpuBillboards,
    /// Current matrices of the model's animation chains.
    chain_matrices: []math.Mat4,
    version: armada.sod.Version,
    lod: ?u8,
};

const State = struct {
    io: Io,
    gpa: Allocator,
    install: armada.install.Install,
    sod_dir: Io.Dir,
    textures: armada.textures.TextureIndex,
    sprite_lib: armada.sprites.Library,
    odfs: armada.odf.Database,
    team_colours: []const armada.teamcolors.Colour = &.{},
    team_index: usize = 0,
    /// Paths relative to `sod_dir`, sorted case-insensitively.
    files: [][]const u8,
    index: usize = 0,
    renderer: render.Renderer = undefined,
    camera: render.OrbitCamera = .{},
    grid: render.Lines = undefined,
    loaded: ?Loaded = null,
    error_text: [128]u8 = undefined,
    error_len: usize = 0,
    /// LOD to show: `auto_lod` = most detailed, a number, or null = all.
    lod_choice: ?u8 = auto_lod,
    show_hardpoints: bool = true,
    show_grid: bool = true,
    show_sprites: bool = true,
    /// Model plus particle reach, for camera framing and clip planes.
    view_radius: f32 = 1,
    show_damage: bool = false,
    assimilated: bool = false,
    show_help: bool = true,
    dragging: enum { none, rotate, pan } = .none,
    /// Seconds since start, for sprite animations.
    time: f32 = 0,
    /// Model animation clock (paused with A).
    anim_time: f32 = 0,
    animate: bool = true,
    initial: ?[]const u8 = null,
};

var state: State = undefined;
const auto_lod: u8 = 255;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var data_path: ?[]const u8 = null;
    var initial: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--data") and i + 1 < args.len) {
            i += 1;
            data_path = args[i];
        } else if (std.mem.eql(u8, args[i], "-h") or std.mem.eql(u8, args[i], "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        } else {
            initial = args[i];
        }
    }

    var install = armada.install.open(io, data_path, init.environ_map) catch |err|
        fail("{s} ({t})", .{ armada.install.explain(err), err });
    const sod_dir = armada.files.openDir(io, install.dir, "SOD") catch
        fail("no SOD folder in {s}", .{install.path});
    const textures = armada.textures.TextureIndex.open(gpa, io, install.dir) catch |err|
        fail("cannot index textures ({t})", .{err});
    var odfs = armada.odf.Database.init(gpa);
    if (armada.files.openDir(io, install.dir, "odf")) |odf_dir_const| {
        var odf_dir = odf_dir_const;
        defer odf_dir.close(io);
        odfs.loadDir(io, odf_dir) catch {};
    } else |_| {}
    var sprite_lib = armada.sprites.Library.init(gpa);
    sprite_lib.loadInstall(io, install.dir) catch |err| std.debug.print("sodview: sprites not loaded ({t})\n", .{err});

    var files: std.ArrayList([]const u8) = .empty;
    var walker = try sod_dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .file and std.ascii.endsWithIgnoreCase(entry.basename, ".sod"))
            try files.append(arena, try arena.dupe(u8, entry.path));
    }
    if (files.items.len == 0) fail("no SOD files found", .{});
    std.mem.sort([]const u8, files.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.ascii.lessThanIgnoreCase(std.fs.path.basename(a), std.fs.path.basename(b));
        }
    }.lessThan);

    state = .{
        .io = io,
        .gpa = gpa,
        .install = install,
        .sod_dir = sod_dir,
        .textures = textures,
        .sprite_lib = sprite_lib,
        .odfs = odfs,
        .files = files.items,
        .initial = initial,
    };

    sapp.run(.{
        .init_cb = onInit,
        .frame_cb = onFrame,
        .event_cb = onEvent,
        .cleanup_cb = onCleanup,
        .width = 1280,
        .height = 800,
        .sample_count = 4,
        .high_dpi = true,
        .window_title = "sodview",
        .logger = .{ .func = render.log.func },
    });
    install.close(io);
}

fn onInit() callconv(.c) void {
    sg.setup(render.gfxDesc());
    var fonts: [8]sdtx.FontDesc = @splat(.{});
    fonts[0] = sdtx.fontOric();
    sdtx.setup(.{ .fonts = fonts, .logger = .{ .func = render.log.func } });
    state.renderer = render.Renderer.init(state.gpa);
    state.team_colours = armada.teamcolors.load(state.odfs.arena(), &state.odfs) catch &.{};
    for (state.team_colours, 0..) |c, i| {
        if (std.ascii.eqlIgnoreCase(c.name, "blue")) state.team_index = i;
    }
    state.grid = makeGrid(1);

    if (state.initial) |want| {
        for (state.files, 0..) |f, i| {
            const base = std.fs.path.basename(f);
            const stem = base[0 .. std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len];
            if (std.ascii.eqlIgnoreCase(stem, want) or std.ascii.eqlIgnoreCase(base, want)) {
                state.index = i;
                break;
            }
        }
    }
    load(state.index);
}

fn makeGrid(radius: f32) render.Lines {
    var verts: std.ArrayList(render.LineVertex) = .empty;
    defer verts.deinit(state.gpa);
    // Grid step: a power of ten that gives about 10-20 lines.
    const step = std.math.pow(f32, 10, @floor(std.math.log10(@max(radius, 0.01) * 2)) - 1);
    const half = step * 10;
    render.renderer.appendGrid(state.gpa, &verts, half, step, 0, .{ 0.3, 0.35, 0.5, 0.5 }) catch {};
    return render.Renderer.makeLines(verts.items);
}

fn unload() void {
    if (state.loaded) |*l| {
        l.gpu.deinit(state.gpa);
        l.markers.deinit();
        l.sprites.deinit(state.gpa);
        l.particles.deinit(state.gpa);
        l.arena.deinit();
        state.loaded = null;
    }
}

fn load(index: usize) void {
    unload();
    state.index = index;
    state.error_len = 0;
    loadInner(index) catch |err| {
        const msg = std.fmt.bufPrint(&state.error_text, "cannot load: {t}", .{err}) catch "cannot load";
        state.error_len = msg.len;
    };
    updateTitle();
}

fn loadInner(index: usize) !void {
    var arena_state = std.heap.ArenaAllocator.init(state.gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const bytes = try state.sod_dir.readFileAlloc(state.io, state.files[index], arena, .limited(256 * 1024 * 1024));
    const file = try arena.create(armada.sod.Sod);
    file.* = try armada.sod.parse(arena, bytes);
    const lod = if (state.lod_choice) |c| (if (c == auto_lod) armada.model.mostDetailedLod(file) orelse 1 else c) else null;
    var m = try armada.model.build(arena, file, .{ .lod = lod, .animate = true, .include_damage = state.show_damage });
    if (state.assimilated) {
        // Borg-assimilated skins: "<texture>_b" where the game has one.
        const batches = try arena.dupe(armada.model.Batch, m.batches);
        for (batches) |*b| {
            if (b.texture.len == 0) continue;
            const name = try std.fmt.allocPrint(arena, "{s}_b", .{b.texture});
            if (state.textures.contains(name)) b.texture = name;
        }
        m.batches = batches;
    }
    var gpu = try state.renderer.upload(state.io, &state.textures, &state.sprite_lib, &m);
    errdefer gpu.deinit(state.gpa);

    var verts: std.ArrayList(render.LineVertex) = .empty;
    const size = @max(m.radius() * 0.02, 0.05);
    for (m.hardpoints) |hp| try render.renderer.appendCross(arena, &verts, hp.position, size, .{ 1, 0.8, 0.2, 1 });

    var instances: std.ArrayList(render.BillboardInstance) = .empty;
    for (m.sprite_nodes) |sn| {
        if (sn.damage and !state.show_damage) continue;
        const node = state.sprite_lib.node(sn.name) orelse continue;
        const sprite = state.sprite_lib.sprite(node.sprite) orelse continue;
        try instances.append(arena, .{
            .position = sn.position,
            .size = node.extent(),
            .sprite = sprite,
            .color = .{ node.colour[0], node.colour[1], node.colour[2], 1 },
            .animation = state.sprite_lib.animation(node.animation),
        });
    }
    var sprites = try state.renderer.makeBillboards(state.io, &state.textures, instances.items);
    errdefer sprites.deinit(state.gpa);

    var emitters: std.ArrayList(render.ParticleEmitter) = .empty;
    // Particles can travel well beyond the mesh (or there may be no mesh);
    // frame the camera on their full reach.
    var view_radius = @max(m.radius(), 0.1);
    for (m.emitters, 0..) |em, i| {
        if (em.damage and !state.show_damage) continue;
        const def = state.sprite_lib.emitter(em.name) orelse continue;
        try emitters.append(arena, .{ .position = em.position, .direction = em.direction, .def = def, .seed = i });
        const reach = @abs(def.velocity) * def.lifespan + def.cloud_radius + @max(def.expansion_rate, 0) * def.lifespan + 1;
        view_radius = @max(view_radius, @sqrt(math.dot(em.position, em.position)) + reach);
    }
    var particles = try state.renderer.makeParticles(state.io, &state.textures, &state.sprite_lib, emitters.items);
    errdefer particles.deinit(state.gpa);

    state.loaded = .{
        .arena = arena_state,
        .model = m,
        .gpu = gpu,
        .sprites = sprites,
        .particles = particles,
        .chain_matrices = try arena.alloc(math.Mat4, m.chains.len),
        .markers = render.Renderer.makeLines(verts.items),
        .version = file.version,
        .lod = lod,
    };
    state.view_radius = view_radius;
    state.camera.min_distance = @max(view_radius * 0.02, 0.01);
    state.camera.frame(m.center(), view_radius);
    state.grid.deinit();
    state.grid = makeGrid(view_radius);
}

fn updateTitle() void {
    var buf: [256]u8 = undefined;
    const title = std.fmt.bufPrintSentinel(&buf, "sodview - {s} ({d}/{d})", .{
        std.fs.path.basename(state.files[state.index]), state.index + 1, state.files.len,
    }, 0) catch return;
    sapp.setWindowTitle(title);
}

fn onFrame() callconv(.c) void {
    state.time += @floatCast(sapp.frameDuration());
    if (state.animate) state.anim_time += @floatCast(sapp.frameDuration());
    const w = sapp.widthf();
    const h = sapp.heightf();
    var action: sg.PassAction = .{};
    action.colors[0] = .{ .load_action = .CLEAR, .clear_value = .{ .r = 0.02, .g = 0.025, .b = 0.05, .a = 1 } };
    sg.beginPass(.{ .action = action, .swapchain = sglue.swapchain() });

    const radius = if (state.loaded != null) state.view_radius else 10;
    const near = @max(state.camera.distance - radius * 4, state.camera.distance * 0.01);
    const far = state.camera.distance + radius * 8;
    const proj = state.renderer.projection(std.math.degreesToRadians(45), w / @max(h, 1), near, far);
    const view_proj = math.mul(proj, state.camera.view());

    if (state.show_grid) state.renderer.drawLines(&state.grid, view_proj);
    if (state.loaded) |*l| {
        const view = state.camera.view();
        for (l.chain_matrices, l.model.chains) |*cm, c| cm.* = c.matrix(state.anim_time);
        const light: render.Light = .{
            .team = if (state.team_colours.len > 0) state.team_colours[state.team_index].rgb else .{ 0, 0.4, 1 },
            .time = state.anim_time,
        };
        state.renderer.drawModel(&l.gpu, view_proj, math.identity, l.chain_matrices, light, .solid);
        if (state.show_sprites) state.renderer.drawBillboards(&l.sprites, view_proj, view, .solid, state.time);
        state.renderer.drawModel(&l.gpu, view_proj, math.identity, l.chain_matrices, light, .additive);
        if (state.show_sprites) state.renderer.drawBillboards(&l.sprites, view_proj, view, .additive, state.time);
        if (state.show_sprites) state.renderer.drawParticles(&l.particles, view_proj, view, state.time);
        if (state.show_hardpoints) state.renderer.drawLines(&l.markers, view_proj);
    }

    drawHud(w, h);
    sdtx.draw();
    sg.endPass();
    sg.commit();
}

fn drawHud(w: f32, h: f32) void {
    sdtx.canvas(w / 2, h / 2);
    sdtx.origin(1, 1);
    sdtx.font(0);
    sdtx.color3f(1, 0.85, 0.4);
    sdtx.print("{s}  ({d}/{d})\n", .{ std.fs.path.basename(state.files[state.index]), state.index + 1, state.files.len });
    sdtx.color3f(0.8, 0.85, 1);
    if (state.loaded) |*l| {
        sdtx.print("{t} v{d}.{d:0>2}  {d} tris  {d} batches  {d} hardpoints\n", .{
            l.version.magic,         l.version.hundredths / 100, l.version.hundredths % 100,
            l.model.triangleCount(), l.model.batches.len,        l.model.hardpoints.len,
        });
        sdtx.print("LOD: ", .{});
        if (l.model.lods.len == 0) {
            sdtx.print("none", .{});
        } else if (l.lod) |n| {
            sdtx.print("{d} of", .{n});
            for (l.model.lods) |x| sdtx.print(" {d}", .{x});
        } else sdtx.print("all", .{});
        sdtx.print("   team colour: {s}   textures missing so far: {d}\n", .{
            if (state.team_colours.len > 0) state.team_colours[state.team_index].name else "-", state.renderer.missing_textures,
        });
    }
    if (state.error_len > 0) {
        sdtx.color3f(1, 0.4, 0.3);
        sdtx.print("{s}\n", .{state.error_text[0..state.error_len]});
    }
    if (state.show_help) {
        sdtx.color3f(0.55, 0.6, 0.7);
        sdtx.pos(0, h / 16 - 5);
        sdtx.print("drag: rotate   right/shift-drag: pan   wheel: zoom\n", .{});
        sdtx.print("left/right: model  pgup/pgdn: +-10  L: LOD  H: hardpoints\n", .{});
        sdtx.print("G: grid  S: sprites  D: damage  A: animation  X: assimilated  T: team colour\n", .{});
        sdtx.print("R: reset camera  F1: hide help  Esc: quit\n", .{});
    }
}

fn onEvent(ev: [*c]const sapp.Event) callconv(.c) void {
    const e = ev.*;
    switch (e.type) {
        .MOUSE_DOWN => {
            const pan = e.mouse_button == .RIGHT or e.mouse_button == .MIDDLE or (e.modifiers & sapp.modifier_shift) != 0;
            state.dragging = if (pan) .pan else .rotate;
        },
        .MOUSE_UP, .MOUSE_LEAVE => state.dragging = .none,
        .MOUSE_MOVE => switch (state.dragging) {
            .rotate => state.camera.rotate(e.mouse_dx, e.mouse_dy),
            .pan => state.camera.pan(e.mouse_dx, e.mouse_dy),
            .none => {},
        },
        .MOUSE_SCROLL => state.camera.zoom(e.scroll_y),
        .KEY_DOWN => {
            const n = state.files.len;
            switch (e.key_code) {
                .RIGHT => load((state.index + 1) % n),
                .LEFT => load((state.index + n - 1) % n),
                .PAGE_DOWN => load(@min(state.index + 10, n - 1)),
                .PAGE_UP => load(state.index -| 10),
                .HOME => load(0),
                .END => load(n - 1),
                .L => {
                    state.lod_choice = nextLod();
                    load(state.index);
                },
                .H => state.show_hardpoints = !state.show_hardpoints,
                .G => state.show_grid = !state.show_grid,
                .S => state.show_sprites = !state.show_sprites,
                .A => state.animate = !state.animate,
                .T => if (state.team_colours.len > 0) {
                    state.team_index = (state.team_index + 1) % state.team_colours.len;
                },
                .X => {
                    state.assimilated = !state.assimilated;
                    load(state.index);
                },
                .D => {
                    state.show_damage = !state.show_damage;
                    load(state.index);
                },
                .F1 => state.show_help = !state.show_help,
                .R => if (state.loaded) |l| state.camera.frame(l.model.center(), state.view_radius),
                .ESCAPE => sapp.requestQuit(),
                else => {},
            }
        },
        else => {},
    }
}

/// Cycles 1 -> 2 -> ... -> last LOD -> all -> 1.
/// Cycles most detailed (auto) -> each LOD -> all -> auto.
fn nextLod() ?u8 {
    const l = state.loaded orelse return auto_lod;
    const lods = l.model.lods;
    const choice = state.lod_choice orelse return auto_lod;
    if (lods.len == 0) return auto_lod;
    if (choice == auto_lod) return lods[0];
    for (lods, 0..) |x, i| {
        if (x == choice) return if (i + 1 < lods.len) lods[i + 1] else null;
    }
    return auto_lod;
}

fn onCleanup() callconv(.c) void {
    unload();
    state.grid.deinit();
    state.renderer.deinit();
    state.textures.deinit(state.io);
    state.sprite_lib.deinit();
    state.odfs.deinit();
    sdtx.shutdown();
    sg.shutdown();
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("sodview: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}
