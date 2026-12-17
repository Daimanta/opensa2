//! map2json: index the original engine's symbols from armada2.map.
//!
//!   map2json [--data <install> | --map <file>]
//!            [-o <symbols.json>] [--summary <modules.md>] [--class <Name>]
//!
//! With no output options it prints the summary to stdout. Outputs are
//! derived from Activision's files: keep them under research/ (git-ignored),
//! never in the repository.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const armada = @import("armada");
const msvc_map = armada.msvc_map;
const demangle = armada.demangle;

const usage =
    \\usage: map2json [--data <install> | --map <file>]
    \\                [-o <symbols.json>] [--summary <modules.md>] [--class <Name>]
    \\
    \\  --data <path>      Armada II install folder; reads its armada2.map
    \\  --map <file>       read this map file instead
    \\  -o <file>          write every symbol, demangled, as JSON
    \\  --summary <file>   write a Markdown overview of object files and classes
    \\  --class <Name>     print one class's members, e.g. --class ScriptInterface
    \\
    \\Without -o, --summary or --class, the summary goes to stdout.
    \\
;

const Entry = struct {
    sym: msvc_map.Symbol,
    dem: demangle.Symbol,
};

const ObjectStats = struct {
    library: ?[]const u8,
    functions: u32 = 0,
    data: u32 = 0,
    classes: std.StringArrayHashMapUnmanaged(void) = .empty,
};

const ClassStats = struct {
    members: u32 = 0,
    virtuals: u32 = 0,
    objects: std.StringArrayHashMapUnmanaged(void) = .empty,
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
    var map_path: ?[]const u8 = null;
    var json_path: ?[]const u8 = null;
    var summary_path: ?[]const u8 = null;
    var class_name: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const takes_value = for ([_][]const u8{ "--data", "--map", "-o", "--summary", "--class" }) |opt| {
            if (std.mem.eql(u8, arg, opt)) break true;
        } else false;
        if (takes_value) {
            i += 1;
            if (i >= args.len) return fail("{s} needs a value", .{arg});
            const value = args[i];
            if (std.mem.eql(u8, arg, "--data")) data_path = value;
            if (std.mem.eql(u8, arg, "--map")) map_path = value;
            if (std.mem.eql(u8, arg, "-o")) json_path = value;
            if (std.mem.eql(u8, arg, "--summary")) summary_path = value;
            if (std.mem.eql(u8, arg, "--class")) class_name = value;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        } else {
            return fail("unexpected argument '{s}'\n\n{s}", .{ arg, usage });
        }
    }

    const text = try readMap(io, arena, data_path, map_path, init.environ_map);
    const map = try msvc_map.parse(arena, text);

    const entries = try arena.alloc(Entry, map.symbols.len);
    for (map.symbols, entries) |sym, *e| {
        e.* = .{ .sym = sym, .dem = try demangle.demangle(arena, sym.name) };
    }

    var stdout_buf: [8192]u8 = undefined;
    var stdout_file: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const stdout = &stdout_file.interface;

    if (json_path) |path| {
        try writeToFile(io, path, map, entries, writeJson);
        std.debug.print("map2json: wrote {d} symbols to {s}\n", .{ entries.len, path });
    }
    if (summary_path) |path| {
        try writeToFile(io, path, map, entries, writeSummary);
        std.debug.print("map2json: wrote summary to {s}\n", .{path});
    }
    if (class_name) |name| {
        try writeClass(stdout, entries, name);
    }
    if (json_path == null and summary_path == null and class_name == null) {
        try writeSummary(stdout, map, entries);
    }
    try stdout.flush();
}

fn readMap(
    io: Io,
    arena: Allocator,
    data_path: ?[]const u8,
    map_path: ?[]const u8,
    environ: *const std.process.Environ.Map,
) ![]const u8 {
    const limit: Io.Limit = .limited(256 * 1024 * 1024);
    if (map_path) |path| {
        return Io.Dir.cwd().readFileAlloc(io, path, arena, limit) catch |err|
            return fail("cannot read {s} ({t})", .{ path, err });
    }
    var install = armada.install.open(io, data_path, environ) catch |err|
        return fail("{s} ({t})", .{ armada.install.explain(err), err });
    defer install.close(io);
    for ([_][]const u8{ "armada2.map", "Armada2.map", "ARMADA2.MAP" }) |name| {
        return install.dir.readFileAlloc(io, name, arena, limit) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return fail("cannot read {s} ({t})", .{ name, err }),
        };
    }
    return fail("no armada2.map in {s}; it ships with the 1.1+ patched game", .{install.path});
}

fn writeToFile(
    io: Io,
    path: []const u8,
    map: msvc_map.MapFile,
    entries: []const Entry,
    comptime writeFn: fn (*Io.Writer, msvc_map.MapFile, []const Entry) anyerror!void,
) !void {
    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);
    const file = cwd.createFile(io, path, .{}) catch |err|
        return fail("cannot create {s} ({t})", .{ path, err });
    defer file.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var fw: Io.File.Writer = .init(file, io, &buf);
    try writeFn(&fw.interface, map, entries);
    try fw.interface.flush();
}

fn hex(buf: *[10]u8, value: u32) []const u8 {
    return std.fmt.bufPrint(buf, "0x{x:0>8}", .{value}) catch unreachable;
}

fn writeJson(out: *Io.Writer, map: msvc_map.MapFile, entries: []const Entry) anyerror!void {
    var s: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_1 } };
    var hb: [10]u8 = undefined;
    try s.beginObject();
    try s.objectField("module");
    try s.write(map.module_name);
    try s.objectField("timestamp");
    try s.write(hex(&hb, map.timestamp));
    try s.objectField("timestamp_text");
    try s.write(map.timestamp_text);
    try s.objectField("preferred_load_address");
    try s.write(hex(&hb, map.preferred_load_address));
    try s.objectField("entry_point");
    try s.write(map.entry_point);
    try s.objectField("sections");
    try s.write(map.sections);

    try s.objectField("symbols");
    try s.beginArray();
    for (entries) |e| {
        try s.write(.{
            .name = e.sym.name,
            .demangled = e.dem.qualified,
            .kind = e.dem.kind,
            .scope = e.dem.scope,
            .access = e.dem.access,
            .va = hex(&hb, e.sym.va),
            .segment = e.sym.address.segment,
            .offset = e.sym.address.offset,
            .function = e.sym.is_function,
            .@"inline" = e.sym.is_inline,
            .static = e.sym.is_static,
            .library = e.sym.library,
            .object = e.sym.object,
        });
    }
    try s.endArray();
    try s.endObject();
    try out.writeAll("\n");
}

fn isClassMember(kind: demangle.Kind) bool {
    return switch (kind) {
        .method, .static_method, .virtual_method, .constructor, .destructor, .operator, .static_member => true,
        else => false,
    };
}

fn writeSummary(out: *Io.Writer, map: msvc_map.MapFile, entries: []const Entry) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var objects: std.StringArrayHashMapUnmanaged(ObjectStats) = .empty;
    var classes: std.StringArrayHashMapUnmanaged(ClassStats) = .empty;
    var functions: usize = 0;
    var unparsed: usize = 0;

    for (entries) |e| {
        if (e.sym.is_function) functions += 1;
        if (e.dem.kind == .unparsed) unparsed += 1;

        const obj = try objects.getOrPut(arena, e.sym.object);
        if (!obj.found_existing) obj.value_ptr.* = .{ .library = e.sym.library };
        if (e.sym.is_function) obj.value_ptr.functions += 1 else obj.value_ptr.data += 1;

        if (e.dem.scope) |scope| {
            if (isClassMember(e.dem.kind) or e.dem.kind == .vftable) {
                try obj.value_ptr.classes.put(arena, scope, {});
                const cls = try classes.getOrPut(arena, scope);
                if (!cls.found_existing) cls.value_ptr.* = .{};
                if (isClassMember(e.dem.kind)) cls.value_ptr.members += 1;
                if (e.dem.kind == .virtual_method) cls.value_ptr.virtuals += 1;
                try cls.value_ptr.objects.put(arena, e.sym.object, {});
            }
        }
    }

    const SortObjects = struct {
        values: []const ObjectStats,
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            return ctx.values[a].functions > ctx.values[b].functions;
        }
    };
    objects.sort(SortObjects{ .values = objects.values() });
    const SortClasses = struct {
        values: []const ClassStats,
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            return ctx.values[a].members > ctx.values[b].members;
        }
    };
    classes.sort(SortClasses{ .values = classes.values() });

    var hb: [10]u8 = undefined;
    try out.print("# {s} symbol summary\n\n", .{map.module_name});
    try out.writeAll("Generated by `map2json` from the game's own linker map. Do not commit.\n\n");
    try out.print("- Built: {s} (timestamp {s})\n", .{ map.timestamp_text, hex(&hb, map.timestamp) });
    try out.print("- Preferred load address: {s}\n", .{hex(&hb, map.preferred_load_address)});
    if (map.entry_point) |ep| try out.print("- Entry point: {x:0>4}:{x:0>8}\n", .{ ep.segment, ep.offset });
    try out.print("- Symbols: {d} ({d} functions), {d} not demangled, {d} unparsed lines\n", .{ entries.len, functions, unparsed, map.skipped_lines });
    try out.print("- Object files: {d}, classes: {d}\n\n", .{ objects.count(), classes.count() });

    try out.writeAll("## Sections\n\n| Segment:offset | Length | Name | Class |\n|---|---:|---|---|\n");
    for (map.sections) |sec| {
        try out.print("| {x:0>4}:{x:0>8} | {d} | `{s}` | {s} |\n", .{ sec.start.segment, sec.start.offset, sec.length, sec.name, sec.class });
    }

    try out.writeAll("\n## Object files\n\nSorted by number of functions. Library objects are the C runtime, D3DX and other linked libraries.\n\n");
    try out.writeAll("| Object | Library | Functions | Data | Classes |\n|---|---|---:|---:|---|\n");
    for (objects.keys(), objects.values()) |name, stats| {
        try out.print("| {s} | {s} | {d} | {d} | ", .{ name, stats.library orelse "", stats.functions, stats.data });
        const keys = stats.classes.keys();
        for (keys[0..@min(keys.len, 6)], 0..) |cls, k| {
            if (k > 0) try out.writeAll(", ");
            try out.print("`{s}`", .{cls});
        }
        if (keys.len > 6) try out.print(" +{d} more", .{keys.len - 6});
        try out.writeAll(" |\n");
    }

    try out.writeAll("\n## Classes\n\nSorted by number of members. `map2json --class <Name>` lists one class.\n\n");
    try out.writeAll("| Class | Members | Virtual | Defined in |\n|---|---:|---:|---|\n");
    for (classes.keys(), classes.values()) |name, stats| {
        try out.print("| `{s}` | {d} | {d} | ", .{ name, stats.members, stats.virtuals });
        for (stats.objects.keys(), 0..) |obj, k| {
            if (k > 0) try out.writeAll(", ");
            try out.writeAll(obj);
        }
        try out.writeAll(" |\n");
    }
}

fn writeClass(out: *Io.Writer, entries: []const Entry, name: []const u8) !void {
    var found: usize = 0;
    var hb: [10]u8 = undefined;
    for (entries) |e| {
        const scope = e.dem.scope orelse continue;
        if (!std.mem.eql(u8, scope, name)) continue;
        found += 1;
        const access = if (e.dem.access) |a| @tagName(a) else "";
        try out.print("{s}  {s:<9} {s:<15} {s:<40} {s}\n", .{
            hex(&hb, e.sym.va), access, @tagName(e.dem.kind), e.dem.name, e.sym.object,
        });
    }
    if (found == 0) {
        try out.print("no symbols with scope '{s}'\n", .{name});
    } else {
        try out.print("\n{d} symbols in {s}\n", .{ found, name });
    }
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("map2json: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}
