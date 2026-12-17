//! sod2obj: export the meshes of a SOD file as Wavefront OBJ.
//!
//!   sod2obj <file.sod> [-o <out.obj>] [--lod <n>]
//!
//! Every mesh node becomes an OBJ object named by its node path, with node
//! transforms applied (world space). Storm3D is left-handed with clockwise
//! front faces; mirroring Z gives right-handed counter-clockwise faces, the
//! OBJ convention, so the vertex order is kept.
//! With --lod, meshes under LOD nodes other than LOD<n> are skipped.

const std = @import("std");
const Io = std.Io;
const armada = @import("armada");
const sod_fmt = armada.sod;

const usage = "usage: sod2obj <file.sod> [-o <out.obj>] [--lod <n>]\n";

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var input: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var lod: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-o") and i + 1 < args.len) {
            i += 1;
            output = args[i];
        } else if (std.mem.eql(u8, arg, "--lod") and i + 1 < args.len) {
            i += 1;
            lod = try std.fmt.allocPrint(arena, "lod{s}", .{args[i]});
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        } else if (input == null) {
            input = arg;
        } else {
            fail("unexpected argument '{s}'\n{s}", .{ arg, usage });
        }
    }
    const in_path = input orelse fail("{s}", .{usage});

    const cwd = Io.Dir.cwd();
    const bytes = cwd.readFileAlloc(io, in_path, arena, .limited(256 * 1024 * 1024)) catch |err|
        fail("cannot read {s} ({t})", .{ in_path, err });
    const sod = sod_fmt.parse(arena, bytes) catch |err| fail("cannot parse {s} ({t})", .{ in_path, err });

    var out_buf: [64 * 1024]u8 = undefined;
    var file: ?Io.File = null;
    defer if (file) |f| f.close(io);
    var fw: Io.File.Writer = if (output) |path| blk: {
        file = cwd.createFile(io, path, .{}) catch |err| fail("cannot create {s} ({t})", .{ path, err });
        break :blk .init(file.?, io, &out_buf);
    } else .init(.stdout(), io, &out_buf);
    const w = &fw.interface;

    try w.print("# {s}: SOD {t} v{d}.{d:0>2}\n", .{ std.fs.path.basename(in_path), sod.version.magic, sod.version.hundredths / 100, sod.version.hundredths % 100 });
    var v_base: usize = 1;
    var t_base: usize = 1;
    for (sod.nodes) |*node| {
        const mesh = switch (node.payload) {
            .mesh => |m| m,
            else => continue,
        };
        if (lod) |want| if (underOtherLod(&sod, node, want)) continue;

        const m = sod.worldTransform(node);
        try w.print("o {s}\n", .{node.name});
        for (mesh.vertices) |v| {
            const p = sod_fmt.transformPoint(m, v);
            try w.print("v {d:.6} {d:.6} {d:.6}\n", .{ p[0], p[1], -p[2] });
        }
        for (mesh.texcoords) |t| try w.print("vt {d:.6} {d:.6}\n", .{ t[0], 1.0 - t[1] });
        for (mesh.groups) |g| {
            try w.print("usemtl {s}\n", .{g.lighting_material});
            for (g.triangles) |tri| {
                try w.print("f {d}/{d} {d}/{d} {d}/{d}\n", .{
                    v_base + tri[0].vertex, t_base + tri[0].texcoord,
                    v_base + tri[1].vertex, t_base + tri[1].texcoord,
                    v_base + tri[2].vertex, t_base + tri[2].texcoord,
                });
            }
        }
        v_base += mesh.vertices.len;
        t_base += mesh.texcoords.len;
    }
    try w.flush();
}

fn underOtherLod(sod: *const sod_fmt.Sod, node: *const sod_fmt.Node, want: []const u8) bool {
    var current = node;
    var depth: usize = 0;
    while (depth < 64) : (depth += 1) {
        if (current.name.len == 4 and std.ascii.startsWithIgnoreCase(current.name, "lod"))
            return !std.ascii.eqlIgnoreCase(current.name, want);
        if (current.parent.len == 0) return false;
        current = sod.findNode(current.parent) orelse return false;
    }
    return false;
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("sod2obj: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}
