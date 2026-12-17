const std = @import("std");

const Tool = struct {
    name: []const u8,
    root: []const u8,
    description: []const u8,
};

/// Command-line tools built alongside the engine library.
/// Each gets an install artifact and a `zig build <name> -- <args>` run step.
const tools = [_]Tool{
    .{
        .name = "a2dump",
        .root = "src/tools/a2dump/main.zig",
        .description = "Inventory an Armada II install and identify every file's format",
    },
    .{
        .name = "sod2obj",
        .root = "src/tools/sod2obj/main.zig",
        .description = "Export a SOD model's meshes as Wavefront OBJ",
    },
    .{
        .name = "missioninfo",
        .root = "src/tools/missioninfo/main.zig",
        .description = "List the exports and imports of the mission script DLLs",
    },
    .{
        .name = "simrun",
        .root = "src/tools/simrun/main.zig",
        .description = "Headless simulation run with a determinism check",
    },
    .{
        .name = "bikref",
        .root = "src/tools/bikref/main.zig",
        .description = "Decode Bink frames with the game's binkw32.dll (reference)",
    },
    .{
        .name = "map2json",
        .root = "src/tools/map2json/main.zig",
        .description = "Turn armada2.map into a JSON symbol index and a module summary",
    },
};

/// Graphical tools built on the `render` module.
const viewers = [_]Tool{
    .{
        .name = "sodview",
        .root = "src/tools/sodview/main.zig",
        .description = "Browse every SOD model with textures",
    },
    .{
        .name = "mapview",
        .root = "src/tools/mapview/main.zig",
        .description = "Show a BZN map with models and paths",
    },
    .{
        .name = "opensa2",
        .root = "src/main.zig",
        .description = "The game: opensa2 itself (src/main.zig, its screens in src/frontend)",
    },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The engine library. Everything reusable (format parsers, install
    // discovery, reverse-engineering helpers) lives here; tools and the game
    // executable are thin front ends over it.
    const armada = b.addModule("armada", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // `-Ddebug`: developer chat commands (/peace, /god, /spawn, ...) and
    // quicksave keys for testing by hand. Off in normal builds.
    const debug = b.option(bool, "debug", "Developer chat commands and quicksave keys (F5/F9)") orelse false;
    const build_options = b.addOptions();
    build_options.addOption(bool, "debug", debug);
    // The version and commit shown in the main menu: release builds set
    // -Dversion from their tag; the commit is the checkout's short hash.
    const version = b.option([]const u8, "version", "Version shown in the main menu (release builds: the tag)") orelse "dev";
    build_options.addOption([]const u8, "version", version);
    build_options.addOption([]const u8, "git_hash", gitHash(b));
    const options_mod = build_options.createModule();

    const test_step = b.step("test", "Run unit tests (needs no game data)");
    const lib_tests = b.addTest(.{ .root_module = armada });
    test_step.dependOn(&b.addRunArtifact(lib_tests).step);

    // Rendering module and graphical viewers (need sokol and, on Linux,
    // X11/GL/ALSA development packages).
    const sokol_dep = b.dependency("sokol", .{ .target = target, .optimize = optimize });
    const render = b.addModule("render", .{
        .root_source_file = b.path("src/render/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "armada", .module = armada },
            .{ .name = "sokol", .module = sokol_dep.module("sokol") },
        },
    });
    // The play module: a map, mission or game running in a window. The
    // opensa2 game runs its missions in it; mapview runs it on its own.
    const play = b.createModule(.{
        .root_source_file = b.path("src/play/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "armada", .module = armada },
            .{ .name = "render", .module = render },
            .{ .name = "sokol", .module = sokol_dep.module("sokol") },
            .{ .name = "build_options", .module = options_mod },
        },
    });
    for (viewers) |viewer| {
        const exe = b.addExecutable(.{
            .name = viewer.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(viewer.root),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "armada", .module = armada },
                    .{ .name = "render", .module = render },
                    .{ .name = "sokol", .module = sokol_dep.module("sokol") },
                    .{ .name = "build_options", .module = options_mod },
                },
            }),
        });
        if (std.mem.eql(u8, viewer.name, "opensa2") or std.mem.eql(u8, viewer.name, "mapview")) exe.root_module.addImport("play", play);
        b.installArtifact(exe);
        const run = b.addRunArtifact(exe);
        run.step.dependOn(b.getInstallStep());
        run.addPassthruArgs();
        b.step(viewer.name, viewer.description).dependOn(&run.step);
    }

    for (tools) |tool| {
        const exe = b.addExecutable(.{
            .name = tool.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(tool.root),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "armada", .module = armada }},
            }),
        });
        b.installArtifact(exe);

        const run = b.addRunArtifact(exe);
        run.step.dependOn(b.getInstallStep());
        run.addPassthruArgs();
        b.step(tool.name, tool.description).dependOn(&run.step);

        const exe_tests = b.addTest(.{ .root_module = exe.root_module });
        test_step.dependOn(&b.addRunArtifact(exe_tests).step);
    }
}

/// The checkout's short commit hash, "-dirty" when it has changes, or
/// "unknown" without git.
fn gitHash(b: *std.Build) []const u8 {
    var code: u8 = 0;
    const out = b.runAllowFail(&.{ "git", "rev-parse", "--short", "HEAD" }, &code, .ignore) catch return "unknown";
    const hash = std.mem.trim(u8, out, " \t\r\n");
    const status = b.runAllowFail(&.{ "git", "status", "--porcelain", "--untracked-files=no" }, &code, .ignore) catch return hash;
    if (std.mem.trim(u8, status, " \t\r\n").len == 0) return hash;
    return b.fmt("{s}-dirty", .{hash});
}
