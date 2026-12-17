//! `a2dump --parse`: run every implemented parser over the whole install.
//!
//! This is phase 1's regression test. Each format reports files parsed,
//! files with warnings (the game accepts them; we note the oddity) and
//! failures (we could not make sense of the file).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const armada = @import("armada");
const sniff = armada.sniff;
const Kind = sniff.Kind;

pub const Options = struct {
    verbose: bool = false,
    /// Restrict to one format.
    only: ?Kind = null,
};

const Tally = struct {
    files: u32 = 0,
    ok: u32 = 0,
    warned: u32 = 0,
    failed: u32 = 0,
};

/// Outcome of parsing one file with a per-file parser.
pub const Outcome = union(enum) {
    ok,
    /// Parsed; `detail` names the first oddity.
    warning: []const u8,
    failed: []const u8,
};

/// What a per-file parser gets besides the bytes.
pub const FileContext = struct {
    io: Io,
    /// Reset after every file.
    arena: Allocator,
    /// The folder containing the file, for includes.
    dir: Io.Dir,
    name: []const u8,

    /// Reads a sibling file (case-insensitively), for include resolution.
    fn read(context: *anyopaque, name: []const u8) ?[]const u8 {
        const self: *FileContext = @ptrCast(@alignCast(context));
        return armada.files.read(self.io, self.dir, self.arena, name, .limited(16 * 1024 * 1024)) catch null;
    }
};

/// A per-file parser: given the file's bytes, parse and report.
pub const FileParser = *const fn (ctx: *FileContext, bytes: []const u8) Outcome;

/// Parsers for formats handled one file at a time. Filled in as phase 1
/// progresses.
fn fileParser(kind: Kind) ?FileParser {
    return switch (kind) {
        .tga => &parseTga,
        .bmp => &parseBmp,
        .palette => &parsePalette,
        .sod => &parseSod,
        .bzn_binary, .bzn_text => &parseBzn,
        .tech_tree => &parseTechTree,
        .sprite_table => &parseSprites,
        .c_script => &parseCScript,
        .block_text => &parseBlocks,
        .key_value => &parseKeyValue,
        else => null,
    };
}

fn parseTga(ctx: *FileContext, bytes: []const u8) Outcome {
    const arena = ctx.arena;
    const img = armada.tga.decode(arena, bytes) catch |err| return .{ .failed = @errorName(err) };
    _ = img;
    return .ok;
}

fn parseBmp(ctx: *FileContext, bytes: []const u8) Outcome {
    const arena = ctx.arena;
    const img = armada.bmp.decode(arena, bytes) catch |err| return .{ .failed = @errorName(err) };
    _ = img;
    return .ok;
}

fn parseSod(ctx: *FileContext, bytes: []const u8) Outcome {
    const arena = ctx.arena;
    const sod = armada.sod.parse(arena, bytes) catch |err| switch (err) {
        error.UnsupportedVersion => return .{ .warning = "unsupported legacy version (StarTrekDB 1.0)" },
        else => return .{ .failed = @errorName(err) },
    };
    const w = sod.warnings;
    if (w.trailing_bytes != 0) return .{ .warning = "trailing bytes" };
    if (w.bad_indices != 0) return .{ .warning = "face indices out of range" };
    if (w.degenerate_polygons != 0) return .{ .warning = "degenerate polygons" };
    return .ok;
}

fn parseBzn(ctx: *FileContext, bytes: []const u8) Outcome {
    const arena = ctx.arena;
    const bzn = armada.bzn.parse(arena, bytes) catch |err| return .{ .failed = @errorName(err) };
    if (bzn.objects.len == 0) return .{ .warning = "no objects" };
    return .ok;
}

fn parseTechTree(ctx: *FileContext, bytes: []const u8) Outcome {
    var tree: armada.tt.TechTree = .{};
    armada.tt.parse(ctx.arena, &tree, ctx.name, bytes, .{ .context = ctx, .read = FileContext.read }) catch |err|
        return .{ .failed = @errorName(err) };
    if (tree.warnings.items.len > 0) return .{ .warning = @tagName(tree.warnings.items[0].kind) };
    if (tree.entries.items.len == 0) return .{ .warning = "empty tech tree" };
    return .ok;
}

fn parseSprites(ctx: *FileContext, bytes: []const u8) Outcome {
    const table = armada.spr.parse(ctx.arena, bytes) catch |err| return .{ .failed = @errorName(err) };
    if (table.warnings.len > 0) return .{ .warning = @tagName(table.warnings[0].kind) };
    return .ok;
}

fn parseCScript(ctx: *FileContext, bytes: []const u8) Outcome {
    var config: armada.cfg.Config = .{};
    armada.cfg.parse(ctx.arena, &config, ctx.name, bytes, .{ .context = ctx, .read = FileContext.read }) catch |err|
        return .{ .failed = @errorName(err) };
    if (config.warnings.items.len > 0) return .{ .warning = @tagName(config.warnings.items[0].kind) };
    return .ok;
}

fn parseBlocks(ctx: *FileContext, bytes: []const u8) Outcome {
    const file = armada.blocks.parse(ctx.arena, bytes) catch |err| return .{ .failed = @errorName(err) };
    if (file.warnings.len > 0) return .{ .warning = @tagName(file.warnings[0].kind) };
    if (file.blocks.len == 0) return .{ .warning = "no blocks" };
    return .ok;
}

/// GUI layout configs use ODF syntax; resolve includes through a one-file
/// ODF database of the folder's contents.
fn parseKeyValue(ctx: *FileContext, bytes: []const u8) Outcome {
    const file = armada.odf.parse(ctx.arena, ctx.name, bytes) catch |err| return .{ .failed = @errorName(err) };
    if (file.warnings.len > 0) return .{ .warning = @tagName(file.warnings[0].kind) };
    for (file.items) |item| switch (item) {
        .include => |inc| if (FileContext.read(ctx, inc.name) == null) return .{ .warning = "missing include" },
        .entry => {},
    };
    return .ok;
}

fn parsePalette(_: *FileContext, bytes: []const u8) Outcome {
    _ = armada.palette.decode(bytes) catch |err| return .{ .failed = @errorName(err) };
    return .ok;
}

/// Returns true when nothing failed.
pub fn run(io: Io, gpa: Allocator, install: *armada.install.Install, out: *Io.Writer, opts: Options) !bool {
    var tallies: [std.enums.values(Kind).len]Tally = @splat(.{});

    if (opts.only == null or opts.only == .odf) {
        tallies[@backingInt(Kind.odf)] = try checkOdf(io, gpa, install, out, opts);
    }

    if (opts.only == null or opts.only == .cfg_header) {
        tallies[@backingInt(Kind.cfg_header)] = try checkCfg(io, gpa, install, out, opts);
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    var walker = try install.dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();

        var head: [sniff.head_len]u8 = undefined;
        const file = entry.dir.openFile(io, entry.basename, .{}) catch continue;
        defer file.close(io);
        const n = file.readPositionalAll(io, &head, 0) catch continue;
        const kind = sniff.classify(entry.basename, head[0..n]);
        if (opts.only) |only| if (only != kind) continue;
        const parser = fileParser(kind) orelse continue;

        const bytes = entry.dir.readFileAlloc(io, entry.basename, arena, .limited(512 * 1024 * 1024)) catch |err| {
            try report(out, &tallies[@backingInt(kind)], entry.path, .{ .failed = @errorName(err) }, opts);
            continue;
        };
        var ctx: FileContext = .{ .io = io, .arena = arena, .dir = entry.dir, .name = entry.basename };
        try report(out, &tallies[@backingInt(kind)], entry.path, parser(&ctx, bytes), opts);
    }

    try out.writeAll("\nParse results\n");
    try out.print("  {s:<12} {s:>6} {s:>6} {s:>8} {s:>7}\n", .{ "format", "files", "ok", "warnings", "failed" });
    var all_ok = true;
    for (tallies, 0..) |t, k| {
        if (t.files == 0) continue;
        try out.print("  {t:<12} {d:>6} {d:>6} {d:>8} {d:>7}\n", .{ @as(Kind, @fromBackingInt(@intCast(k))), t.files, t.ok, t.warned, t.failed });
        if (t.failed > 0) all_ok = false;
    }
    return all_ok;
}

fn report(out: *Io.Writer, tally: *Tally, path: []const u8, outcome: Outcome, opts: Options) !void {
    tally.files += 1;
    switch (outcome) {
        .ok => tally.ok += 1,
        .warning => |d| {
            tally.warned += 1;
            if (opts.verbose) try out.print("warning  {s}: {s}\n", .{ path, d });
        },
        .failed => |d| {
            tally.failed += 1;
            try out.print("FAILED   {s}: {s}\n", .{ path, d });
        },
    }
}

/// ODFs are checked as a set: load all, then resolve each one so that
/// includes are exercised too.
fn checkOdf(io: Io, gpa: Allocator, install: *armada.install.Install, out: *Io.Writer, opts: Options) !Tally {
    const odf = armada.odf;
    var tally: Tally = .{};
    var odf_dir = install.dir.openDir(io, "odf", .{ .iterate = true }) catch
        install.dir.openDir(io, "ODF", .{ .iterate = true }) catch return tally;
    defer odf_dir.close(io);

    var db = odf.Database.init(gpa);
    defer db.deinit();
    try db.loadDir(io, odf_dir);

    var warning_kinds: [std.enums.values(odf.Warning.Kind).len]u32 = @splat(0);
    for (db.files.keys(), db.files.values()) |key, file| {
        tally.files += 1;
        var obj = db.resolve(gpa, key) catch |err| {
            tally.failed += 1;
            try out.print("FAILED   odf/{s}/{s}: {t}\n", .{ db.folders.get(key).?, file.name, err });
            continue;
        };
        odf.deinitObject(&obj, gpa);

        if (file.warnings.len == 0) {
            tally.ok += 1;
            continue;
        }
        tally.warned += 1;
        for (file.warnings) |w| {
            warning_kinds[@backingInt(w.kind)] += 1;
            if (opts.verbose) try out.print("warning  odf/{s}/{s}:{d}: {t}\n", .{ db.folders.get(key).?, file.name, w.line, w.kind });
        }
    }
    var any = false;
    for (warning_kinds, 0..) |count, k| {
        if (count == 0) continue;
        if (!any) try out.writeAll("ODF warnings:");
        any = true;
        try out.print(" {t} x{d}", .{ @as(odf.Warning.Kind, @fromBackingInt(@intCast(k))), count });
    }
    if (any) try out.writeAll("\n");
    return tally;
}

/// Reads included headers from the install root, matching names
/// case-insensitively (the game ran on case-insensitive Windows).
const CfgIncludes = struct {
    io: Io,
    dir: Io.Dir,
    arena: Allocator,

    fn read(context: *anyopaque, name: []const u8) ?[]const u8 {
        const self: *CfgIncludes = @ptrCast(@alignCast(context));
        return armada.files.read(self.io, self.dir, self.arena, name, .limited(16 * 1024 * 1024)) catch null;
    }
};

/// Each top-level header in the install root is parsed with its includes,
/// the way the engine loads it.
fn checkCfg(io: Io, gpa: Allocator, install: *armada.install.Install, out: *Io.Writer, opts: Options) !Tally {
    const cfg = armada.cfg;
    var tally: Tally = .{};
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Headers included by another header are checked through that one.
    var names: std.ArrayList([]const u8) = .empty;
    var included: std.StringHashMapUnmanaged(void) = .empty;
    var it = install.dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.ascii.endsWithIgnoreCase(entry.name, ".h")) continue;
        const name = try arena.dupe(u8, entry.name);
        try names.append(arena, name);
        const src = armada.files.read(io, install.dir, arena, name, .limited(16 * 1024 * 1024)) catch continue;
        var lines = std.mem.splitScalar(u8, src, '\n');
        while (lines.next()) |line| {
            const t = std.mem.trim(u8, line, " \t\r");
            if (!std.mem.startsWith(u8, t, "#include")) continue;
            const inc = std.mem.trim(u8, t["#include".len..], " \t\"<>");
            try included.put(arena, try std.ascii.allocLowerString(arena, inc), {});
        }
    }

    var includes: CfgIncludes = .{ .io = io, .dir = install.dir, .arena = arena };
    for (names.items) |name| {
        const lower = try std.ascii.allocLowerString(arena, name);
        if (included.contains(lower)) continue;
        const src = armada.files.read(io, install.dir, arena, name, .limited(16 * 1024 * 1024)) catch continue;
        var config: cfg.Config = .{};
        try cfg.parse(arena, &config, name, src, .{ .context = &includes, .read = CfgIncludes.read });

        tally.files += 1;
        if (config.warnings.items.len == 0) {
            tally.ok += 1;
        } else {
            tally.warned += 1;
        }
        if (opts.verbose) {
            try out.print("cfg      {s}: {d} values, {d} structs\n", .{ name, config.decls.count(), config.structs.count() });
            for (config.warnings.items) |w| {
                try out.print("warning  {s}:{d}: {t} {s}\n", .{ w.file, w.line, w.kind, w.detail });
            }
        }
    }
    return tally;
}
