//! a2dump: walk an Armada II install and report what every file is.
//!
//!   a2dump [--data <install>] [--json] [--list <kind>]
//!
//! The default report groups files by extension and shows which format the
//! sniffer identified and in which roadmap phase it gets a parser. Later
//! phases extend this into a full parse-everything regression run.

const std = @import("std");
const Io = std.Io;
const armada = @import("armada");
const parse = @import("parse.zig");
const sniff = armada.sniff;
const Kind = sniff.Kind;

const kind_count = std.enums.values(Kind).len;

const usage =
    \\usage: a2dump [--data <install>] [--json] [--list <kind>]
    \\       a2dump [--data <install>] --parse [--only <kind>] [--verbose]
    \\
    \\  --data <path>   Armada II install folder (else $OPENSA2_DATA, else
    \\                  the usual install locations)
    \\  --json          machine-readable output
    \\  --list <kind>   print the path of every file of one kind, e.g.
    \\                  --list pe_image   (kinds: see the report)
    \\  --parse         run every implemented parser on every file; exit
    \\                  status 1 if anything fails to parse
    \\  --only <kind>   with --parse: just this format
    \\  --verbose       with --parse: also list every warning
    \\
;

const SodKey = struct {
    magic: sniff.SodMagic,
    version_bits: u32,
};

const ExtStats = struct {
    ext: []const u8,
    files: u32 = 0,
    bytes: u64 = 0,
    kinds: [kind_count]u32 = @splat(0),
};

pub fn main(init: std.process.Init) !void {
    run(init) catch |err| switch (err) {
        // Output piped into something that stopped reading (`| head`).
        error.WriteFailed => return,
        else => return err,
    };
}

fn run(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var data_path: ?[]const u8 = null;
    var json = false;
    var list_kind: ?Kind = null;
    var parse_mode = false;
    var parse_opts: parse.Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--data")) {
            i += 1;
            if (i >= args.len) return fail("--data needs a path", .{});
            data_path = args[i];
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--list")) {
            i += 1;
            if (i >= args.len) return fail("--list needs a kind", .{});
            list_kind = std.meta.stringToEnum(Kind, args[i]) orelse
                return fail("unknown kind '{s}'", .{args[i]});
        } else if (std.mem.eql(u8, arg, "--parse")) {
            parse_mode = true;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            parse_opts.verbose = true;
        } else if (std.mem.eql(u8, arg, "--only")) {
            i += 1;
            if (i >= args.len) return fail("--only needs a kind", .{});
            parse_opts.only = std.meta.stringToEnum(Kind, args[i]) orelse
                return fail("unknown kind '{s}'", .{args[i]});
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        } else {
            return fail("unexpected argument '{s}'\n\n{s}", .{ arg, usage });
        }
    }

    var install = armada.install.open(io, data_path, init.environ_map) catch |err| {
        return fail("{s} ({t})", .{ armada.install.explain(err), err });
    };
    defer install.close(io);

    var out_buf: [8192]u8 = undefined;
    var out_file: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_file.interface;

    if (parse_mode) {
        const ok = try parse.run(io, init.gpa, &install, out, parse_opts);
        try out.flush();
        if (!ok) std.process.exit(1);
        return;
    }

    var by_ext: std.StringArrayHashMapUnmanaged(ExtStats) = .empty;
    var totals: [kind_count]u32 = @splat(0);
    var total_files: u32 = 0;
    var total_bytes: u64 = 0;
    var unreadable: u32 = 0;
    var sod_versions: std.AutoArrayHashMapUnmanaged(SodKey, u32) = .empty;

    var walker = try install.dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;

        var head: [sniff.head_len]u8 = undefined;
        const file = entry.dir.openFile(io, entry.basename, .{}) catch {
            unreadable += 1;
            continue;
        };
        defer file.close(io);
        const size = (file.stat(io) catch {
            unreadable += 1;
            continue;
        }).size;
        const n = file.readPositionalAll(io, &head, 0) catch {
            unreadable += 1;
            continue;
        };
        const kind = sniff.classify(entry.basename, head[0..n]);
        if (sniff.sodVersion(head[0..n])) |v| {
            const key: SodKey = .{ .magic = v.magic, .version_bits = @bitCast(v.version) };
            (try sod_versions.getOrPutValue(arena, key, 0)).value_ptr.* += 1;
        }

        if (list_kind) |wanted| {
            if (kind == wanted) try out.print("{s}\n", .{entry.path});
            continue;
        }

        var ext_buf: [16]u8 = undefined;
        const ext = sniff.lowerExtension(entry.basename, &ext_buf);
        const gop = try by_ext.getOrPut(arena, ext);
        if (!gop.found_existing) {
            const owned = try arena.dupe(u8, ext);
            gop.key_ptr.* = owned;
            gop.value_ptr.* = .{ .ext = owned };
        }
        gop.value_ptr.files += 1;
        gop.value_ptr.bytes += size;
        gop.value_ptr.kinds[@backingInt(kind)] += 1;
        totals[@backingInt(kind)] += 1;
        total_files += 1;
        total_bytes += size;
    }

    if (list_kind != null) return out.flush();

    const stats = by_ext.values();
    std.mem.sort(ExtStats, stats, {}, struct {
        fn lessThan(_: void, a: ExtStats, b: ExtStats) bool {
            if (a.files != b.files) return a.files > b.files;
            return std.mem.lessThan(u8, a.ext, b.ext);
        }
    }.lessThan);

    if (json) {
        try writeJson(out, install, stats, totals, total_files, total_bytes, unreadable);
    } else {
        try writeReport(out, install, stats, totals, total_files, total_bytes, unreadable);
        const SortSod = struct {
            keys: []const SodKey,
            pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                const ka = ctx.keys[a];
                const kb = ctx.keys[b];
                if (ka.magic != kb.magic) return @backingInt(ka.magic) > @backingInt(kb.magic);
                return @as(f32, @bitCast(ka.version_bits)) < @as(f32, @bitCast(kb.version_bits));
            }
        };
        sod_versions.sort(SortSod{ .keys = sod_versions.keys() });
        try out.writeAll("\nSOD mesh versions\n");
        for (sod_versions.keys(), sod_versions.values()) |key, count| {
            const version: f32 = @bitCast(key.version_bits);
            try out.print("  {t:<13} v{d:.2}  {d:>4} files\n", .{ key.magic, version, count });
        }
    }
    try out.flush();
}

fn writeReport(
    out: *Io.Writer,
    install: armada.install.Install,
    stats: []const ExtStats,
    totals: [kind_count]u32,
    total_files: u32,
    total_bytes: u64,
    unreadable: u32,
) !void {
    try out.print("Armada II install: {s}\n(found via {s})\n\n", .{ install.path, install.source.describe() });
    var size_buf: [32]u8 = undefined;
    try out.print("{d} files, {s}", .{ total_files, humanSize(&size_buf, total_bytes) });
    if (unreadable > 0) try out.print(", {d} unreadable", .{unreadable});
    try out.writeAll("\n\nBy extension\n");
    try out.print("  {s:<8} {s:>6} {s:>10}  {s}\n", .{ "ext", "files", "size", "identified as" });
    for (stats) |s| {
        const ext = if (s.ext.len == 0) "(none)" else s.ext;
        try out.print("  {s:<8} {d:>6} {s:>10}  ", .{ ext, s.files, humanSize(&size_buf, s.bytes) });
        var first = true;
        for (s.kinds, 0..) |count, k| {
            if (count == 0) continue;
            if (!first) try out.writeAll(", ");
            first = false;
            const kind: Kind = @fromBackingInt(@intCast(k));
            if (count == s.files) {
                try out.print("{t}", .{kind});
            } else {
                try out.print("{t} x{d}", .{ kind, count });
            }
        }
        try out.writeAll("\n");
    }

    try out.writeAll("\nBy format\n");
    try out.print("  {s:<12} {s:>6}  {s:<26} {s}\n", .{ "kind", "files", "description", "parser" });
    for (totals, 0..) |count, k| {
        if (count == 0) continue;
        const kind: Kind = @fromBackingInt(@intCast(k));
        try out.print("  {t:<12} {d:>6}  {s:<26} ", .{ kind, count, kind.describe() });
        if (kind.parserPhase()) |phase| {
            try out.print("phase {d}\n", .{phase});
        } else {
            try out.writeAll("-\n");
        }
    }
}

fn writeJson(
    out: *Io.Writer,
    install: armada.install.Install,
    stats: []const ExtStats,
    totals: [kind_count]u32,
    total_files: u32,
    total_bytes: u64,
    unreadable: u32,
) !void {
    var s: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
    try s.beginObject();
    try s.objectField("install");
    try s.write(install.path);
    try s.objectField("files");
    try s.write(total_files);
    try s.objectField("bytes");
    try s.write(total_bytes);
    try s.objectField("unreadable");
    try s.write(unreadable);

    try s.objectField("by_kind");
    try s.beginObject();
    for (totals, 0..) |count, k| {
        if (count == 0) continue;
        try s.objectField(@tagName(@as(Kind, @fromBackingInt(@intCast(k)))));
        try s.write(count);
    }
    try s.endObject();

    try s.objectField("by_extension");
    try s.beginArray();
    for (stats) |st| {
        try s.beginObject();
        try s.objectField("ext");
        try s.write(st.ext);
        try s.objectField("files");
        try s.write(st.files);
        try s.objectField("bytes");
        try s.write(st.bytes);
        try s.objectField("kinds");
        try s.beginObject();
        for (st.kinds, 0..) |count, k| {
            if (count == 0) continue;
            try s.objectField(@tagName(@as(Kind, @fromBackingInt(@intCast(k)))));
            try s.write(count);
        }
        try s.endObject();
        try s.endObject();
    }
    try s.endArray();
    try s.endObject();
    try out.writeAll("\n");
}

/// "12.3 MB"-style size, formatted into `buf`.
fn humanSize(buf: []u8, bytes: u64) []const u8 {
    const units = [_][]const u8{ "B", "KB", "MB", "GB" };
    var value: f64 = @floatFromInt(bytes);
    var unit: usize = 0;
    while (value >= 1024 and unit + 1 < units.len) : (unit += 1) value /= 1024;
    return if (unit == 0)
        std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "?"
    else
        std.fmt.bufPrint(buf, "{d:.1} {s}", .{ value, units[unit] }) catch "?";
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("a2dump: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}
