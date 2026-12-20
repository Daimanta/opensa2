//! BZN: map and save-game files (Battlezone heritage).
//!
//! A short text header, then (in the binary mode every shipped map uses) a
//! stream of tagged values: `u32 tag, u32 size, size bytes`. The stream has
//! no field names; meaning comes from the order the engine reads it in.
//! Structure recovered so far:
//!
//!   "version [1] =\r\n2173\r\nBinaryMode [1] =\r\ntrue\r\n"
//!   header values          game type, GUID, map name key, file name,
//!                          map bounds, tech tree, player slots, ...
//!   i32 object count
//!   objects                each: u16 n, chars[n] odf, i32 sequence,
//!                          vec3 position, i32 team, chars[40] label,
//!                          u32 handle, matrix transform, then
//!                          class-specific values (decoded per class later)
//!   ...                    team/AI state (trails the last object's payload)
//!   chars[40] mission class ("EmptyMission", ...), u32, chars[64] x2,
//!   bytes map name, i32
//!   i32 path count
//!   paths                  each: bytes[4], i32 n, chars[n] name, i32 k,
//!                          vec3[k] points, bytes[4] kind, f32, i32
//!
//! See docs/formats/bzn.md.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Tag = enum(u32) {
    bytes = 0,
    byte = 1,
    chars = 2,
    u16 = 3,
    i32 = 4,
    f32 = 5,
    u32 = 8,
    vec3 = 9,
    matrix = 11,
    _,
};

pub const Value = struct {
    tag: Tag,
    data: []const u8,

    pub fn asI32(v: Value) ?i32 {
        if (v.data.len != 4) return null;
        return std.mem.readInt(i32, v.data[0..4], .little);
    }

    pub fn asU32(v: Value) ?u32 {
        if (v.data.len != 4) return null;
        return std.mem.readInt(u32, v.data[0..4], .little);
    }

    pub fn asU16(v: Value) ?u16 {
        if (v.data.len != 2) return null;
        return std.mem.readInt(u16, v.data[0..2], .little);
    }

    pub fn asF32(v: Value) ?f32 {
        return @bitCast(v.asU32() orelse return null);
    }

    pub fn asByte(v: Value) ?u8 {
        return if (v.data.len == 1) v.data[0] else null;
    }

    /// Fixed-size char arrays are NUL-padded; this trims at the first NUL.
    pub fn asString(v: Value) []const u8 {
        const end = std.mem.indexOfScalar(u8, v.data, 0) orelse v.data.len;
        return v.data[0..end];
    }

    pub fn vec3Count(v: Value) usize {
        return if (v.tag == .vec3) v.data.len / 12 else 0;
    }

    pub fn vec3At(v: Value, i: usize) [3]f32 {
        return readFloats(3, v.data[i * 12 ..][0..12]);
    }

    pub fn asMatrix(v: Value) ?[12]f32 {
        if (v.tag != .matrix or v.data.len != 48) return null;
        return readFloats(12, v.data[0..48]);
    }
};

fn readFloats(comptime n: usize, bytes: *const [n * 4]u8) [n]f32 {
    var out: [n]f32 = undefined;
    for (&out, 0..) |*f, i| f.* = @bitCast(std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little));
    return out;
}

pub const Object = struct {
    /// ODF base name without extension ("fdestroy", "dlight").
    odf: []const u8,
    /// Sequence number; the high bit is set on every shipped object.
    sequence: u32,
    position: [3]f32,
    team: i32,
    /// Unique label ("dlight2219"); missions refer to objects by label.
    label: []const u8,
    /// Runtime pointer from the saving process; meaningless on load.
    handle: u32,
    /// Row-major 3x4, translation last.
    transform: [12]f32,
    /// Class-specific values, not yet decoded. For the last object this
    /// also contains the team/AI state that follows the object list.
    payload: []const Value,
};

pub const Path = struct {
    name: []const u8,
    points: []const [3]f32,
    /// The path type (AiPath +0x8, read by AiPath::Load): 2 loops back to
    /// the first point (CraftProcess::Move_To_Formation).
    kind: u32,
    /// Usually 0.01.
    unknown: f32,
};

/// A player slot from the header. Team n is slot n; slot 0 is the
/// neutral team (kind "empty").
pub const PlayerSlot = struct {
    /// "player", "ai-mission", "empty", ...
    kind: []const u8,
    /// "federation", "borg", ...; empty when chosen at game setup.
    race: []const u8,
    /// Explicit RGB, or null for the default (-1 in every shipped map).
    colour: ?[3]f32,
    /// Display name ("Federation", "Alpha Theta 6"; empty if unset).
    name: []const u8 = "",
    /// Colour by name, from the game's colour table (teamcolor.odf):
    /// "federation", "gray", "empty", ...; empty if the map has none.
    colour_name: []const u8 = "",
};

/// The map's bounds from `header`: the first two consecutive vec3 values
/// (after the file names): minimum and maximum corner, e.g. (0, -1250, 0)
/// and (14000, 2500, 8000).
pub fn mapBounds(header: []const Value) ?[2][3]f32 {
    var i: usize = 0;
    while (i + 1 < header.len) : (i += 1) {
        if (header[i].tag == .vec3 and header[i + 1].tag == .vec3 and header[i].vec3Count() == 1 and header[i + 1].vec3Count() == 1)
            return .{ header[i].vec3At(0), header[i + 1].vec3At(0) };
    }
    return null;
}

/// Finds the player slots in `header`: bytes kind, i32, i32 n,
/// [bytes race if n > 0], 4 x f32 colour.
pub fn playerSlots(arena: Allocator, header: []const Value) Allocator.Error![]PlayerSlot {
    var out: std.ArrayList(PlayerSlot) = .empty;
    var i: usize = 0;
    while (i + 7 <= header.len) : (i += 1) {
        const v = header[i..];
        if (v[1].tag != .i32 or v[2].tag != .i32) continue;
        // A slot whose kind is empty has its length (0) and no string
        // (fed03's teams 2 and 3): it still takes its team's place. Each
        // slot follows the previous one's position (a vec3).
        const kindless = v[0].tag == .i32 and v[0].asI32() == 0 and v[1].asI32() == -1 and i > 0 and header[i - 1].tag == .vec3;
        if (v[0].tag != .bytes and !kindless) continue;
        const kind = if (kindless) "empty" else v[0].asString();
        if (!isSlotKind(kind)) continue;
        const race_len = v[2].asI32() orelse continue;
        var j: usize = 3;
        var race: []const u8 = "";
        if (race_len > 0) {
            if (v[3].tag != .bytes) continue;
            race = v[3].asString();
            j = 4;
        }
        if (i + j + 4 > header.len) break;
        var rgb: [4]f32 = undefined;
        var ok = true;
        for (&rgb, v[j .. j + 4]) |*c, x| {
            if (x.tag != .f32) ok = false;
            c.* = x.asF32() orelse 0;
        }
        if (!ok) continue;
        // Then: i32 n [bytes display name], i32 n [bytes colour name].
        var k = i + j + 4;
        var strs: [2][]const u8 = .{ "", "" };
        for (&strs) |*str| {
            if (k >= header.len or header[k].tag != .i32) break;
            const len = header[k].asI32() orelse break;
            k += 1;
            if (len > 0) {
                if (k >= header.len or header[k].tag != .bytes) break;
                str.* = header[k].asString();
                k += 1;
            }
        }
        try out.append(arena, .{
            .kind = kind,
            .race = race,
            .colour = if (rgb[0] >= 0 and rgb[1] >= 0 and rgb[2] >= 0) .{ rgb[0], rgb[1], rgb[2] } else null,
            .name = strs[0],
            .colour_name = strs[1],
        });
        i += j + 3;
    }
    return out.items;
}

fn isSlotKind(s: []const u8) bool {
    for ([_][]const u8{ "player", "empty", "ai-mission", "ai", "computer", "open", "closed" }) |k| {
        if (std.ascii.eqlIgnoreCase(s, k)) return true;
    }
    return false;
}

/// Teams 0-8 (Team::s_pTeamList).
pub const team_count = 9;

pub const Bzn = struct {
    version: u32,
    /// Every value in file order.
    values: []const Value,
    /// Values before the object count.
    header: []const Value,
    objects: []const Object,
    /// AiMission class driving the map ("EmptyMission" for skirmish maps).
    mission_class: []const u8,
    /// Display name or localisation key of the map.
    map_name: []const u8,
    paths: []const Path,

    pub fn findPath(self: *const Bzn, name: []const u8) ?*const Path {
        for (self.paths) |*p| if (std.ascii.eqlIgnoreCase(p.name, name)) return p;
        return null;
    }

    /// The map's ambient light colour (the game's g_ambient, saved as
    /// AmbientRed/Green/Blue by SaveGame_MainSave): the three floats after
    /// the header's last one-byte value, if there are such.
    pub fn ambient(self: *const Bzn) ?[3]f32 {
        return ambientIn(self.header);
    }

    /// Each team's colour index (TeamColor order, see
    /// teamcolors.colour_names) from the team records that end the last
    /// object's payload (Team::LoadAll / Team::Load, 0x496350). Version
    /// 2173 maps store 13 values per team for teams 0-8; the colour index
    /// is the record's second-to-last value (the last is the minimap
    /// colour). Null when the file does not end that way.
    /// The map's starting stardate (MapDetails, copied to the game's start
    /// stardate by UpdateGameFromMapDetails): the f32 after the tech tree
    /// file name ("a2_fed01.tt" then 54522.2).
    pub fn stardate(self: *const Bzn) ?f32 {
        const h = self.header;
        var i: usize = 0;
        while (i + 1 < h.len) : (i += 1) {
            if (h[i].tag != .bytes or !std.ascii.endsWithIgnoreCase(h[i].asString(), ".tt")) continue;
            if (h[i + 1].tag == .f32) return h[i + 1].asF32();
        }
        return null;
    }

    pub fn teamColourIndices(self: *const Bzn) ?[team_count]i32 {
        return self.teamRecordInts(11);
    }

    /// Each team's minimap colour index (Team+0x14, SetMapColor): the
    /// record's last value. The game also draws chat input in it.
    pub fn teamMapColourIndices(self: *const Bzn) ?[team_count]i32 {
        return self.teamRecordInts(12);
    }

    fn teamRecordInts(self: *const Bzn, field: usize) ?[team_count]i32 {
        if (self.objects.len == 0) return null;
        const payload = self.objects[self.objects.len - 1].payload;
        const record = 13;
        if (payload.len < team_count * record) return null;
        const records = payload[payload.len - team_count * record ..];
        var out: [team_count]i32 = undefined;
        for (&out, 0..) |*c, t| {
            const r = records[t * record ..][0..record];
            if (r[11].tag != .i32 or r[12].tag != .i32 or r[7].tag != .i32) return null;
            c.* = r[field].asI32().?;
        }
        return out;
    }

    pub fn findObject(self: *const Bzn, label: []const u8) ?*const Object {
        for (self.objects) |*o| if (std.ascii.eqlIgnoreCase(o.label, label)) return o;
        return null;
    }
};

pub const Error = error{
    NotABzn,
    /// The shipped maps are all binary; text-mode bodies are not handled yet.
    TextModeUnsupported,
    Truncated,
    /// The object section or the trailing mission/path block was not where
    /// the layout says it should be.
    UnexpectedLayout,
} || Allocator.Error;

pub const TextHeader = struct {
    version: u32,
    binary: bool,
    body_offset: usize,
};

pub fn readTextHeader(bytes: []const u8) Error!TextHeader {
    var pos: usize = 0;
    const version_text = try headerField(bytes, &pos, "version");
    const binary_text = try headerField(bytes, &pos, "BinaryMode");
    return .{
        .version = std.fmt.parseInt(u32, version_text, 10) catch return error.NotABzn,
        .binary = std.ascii.eqlIgnoreCase(binary_text, "true"),
        .body_offset = pos,
    };
}

/// `name [1] =\r\nvalue\r\n`
fn headerField(bytes: []const u8, pos: *usize, name: []const u8) Error![]const u8 {
    const label_end = std.mem.indexOfScalarPos(u8, bytes, pos.*, '\n') orelse return error.NotABzn;
    const label = std.mem.trim(u8, bytes[pos.*..label_end], " \r");
    if (!std.mem.startsWith(u8, label, name) or label[label.len - 1] != '=') return error.NotABzn;
    const value_end = std.mem.indexOfScalarPos(u8, bytes, label_end + 1, '\n') orelse return error.NotABzn;
    pos.* = value_end + 1;
    return std.mem.trim(u8, bytes[label_end + 1 .. value_end], " \r");
}

/// Splits the binary body into values. Data slices point into `bytes`.
pub fn tokenize(arena: Allocator, bytes: []const u8, offset: usize) Error![]Value {
    var values: std.ArrayList(Value) = .empty;
    var pos = offset;
    while (pos < bytes.len) {
        if (bytes.len - pos < 8) return error.Truncated;
        const tag = std.mem.readInt(u32, bytes[pos..][0..4], .little);
        const size = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
        pos += 8;
        if (size > bytes.len - pos) return error.Truncated;
        try values.append(arena, .{ .tag = @fromBackingInt(@intCast(tag)), .data = bytes[pos .. pos + size] });
        pos += size;
    }
    return values.items;
}

pub fn parse(arena: Allocator, bytes: []const u8) Error!Bzn {
    const header = try readTextHeader(bytes);
    if (!header.binary) return error.TextModeUnsupported;
    const values = try tokenize(arena, bytes, header.body_offset);

    // Objects: find the first object header; the value before it is the
    // declared count, and exactly that many headers must follow.
    var starts: std.ArrayList(usize) = .empty;
    for (0..values.len) |i| {
        if (isObjectStart(values, i)) try starts.append(arena, i);
    }
    if (starts.items.len == 0) return error.UnexpectedLayout;
    const first = starts.items[0];
    if (first == 0) return error.UnexpectedLayout;
    const declared = values[first - 1].asI32() orelse return error.UnexpectedLayout;
    if (declared < 0 or @as(usize, @intCast(declared)) != starts.items.len) return error.UnexpectedLayout;

    // Trailer, found from the end: paths are 8 values each, preceded by
    // their count and the 7-value mission block.
    const trailer = try findTrailer(values, starts.items[starts.items.len - 1]);

    const objects = try arena.alloc(Object, starts.items.len);
    for (objects, starts.items, 0..) |*obj, start, n| {
        const end = if (n + 1 < starts.items.len) starts.items[n + 1] else trailer.mission_index;
        const v = values[start..];
        obj.* = .{
            .odf = v[1].asString(),
            .sequence = v[2].asU32().?,
            .position = v[3].vec3At(0),
            .team = v[4].asI32().?,
            .label = v[5].asString(),
            .handle = v[6].asU32().?,
            .transform = v[7].asMatrix().?,
            .payload = values[start + 8 .. end],
        };
    }

    const paths = try arena.alloc(Path, trailer.path_count);
    for (paths, 0..) |*p, n| {
        const v = values[trailer.paths_index + n * 8 ..];
        const points = try arena.alloc([3]f32, v[4].vec3Count());
        for (points, 0..) |*pt, k| pt.* = v[4].vec3At(k);
        p.* = .{
            .name = v[2].asString(),
            .points = points,
            .kind = std.mem.readInt(u32, v[5].data[0..4], .little),
            .unknown = v[6].asF32().?,
        };
    }

    return .{
        .version = header.version,
        .values = values,
        .header = values[0 .. first - 1],
        .objects = objects,
        .mission_class = values[trailer.mission_index].asString(),
        .map_name = values[trailer.mission_index + 4].asString(),
        .paths = paths,
    };
}

fn isObjectStart(v: []const Value, i: usize) bool {
    if (i + 8 > v.len) return false;
    const name_len = v[i].asU16() orelse return false;
    return v[i].tag == .u16 and
        v[i + 1].tag == .chars and v[i + 1].data.len == name_len and
        v[i + 2].tag == .i32 and
        v[i + 3].tag == .vec3 and v[i + 3].data.len == 12 and
        v[i + 4].tag == .i32 and
        v[i + 5].tag == .chars and v[i + 5].data.len == 40 and
        v[i + 6].tag == .u32 and
        v[i + 7].tag == .matrix and v[i + 7].data.len == 48;
}

fn isPathStart(v: []const Value, i: usize) bool {
    if (i + 8 > v.len) return false;
    const name_len = v[i + 1].asI32() orelse return false;
    const count = v[i + 3].asI32() orelse return false;
    if (name_len < 0 or count < 0) return false;
    return v[i].tag == .bytes and v[i].data.len == 4 and
        v[i + 1].tag == .i32 and
        v[i + 2].tag == .chars and v[i + 2].data.len == @as(usize, @intCast(name_len)) and
        v[i + 3].tag == .i32 and
        v[i + 4].tag == .vec3 and v[i + 4].data.len == 12 * @as(usize, @intCast(count)) and
        v[i + 5].tag == .bytes and v[i + 5].data.len == 4 and
        v[i + 6].tag == .f32 and
        v[i + 7].tag == .i32;
}

const Trailer = struct {
    mission_index: usize,
    paths_index: usize,
    path_count: usize,
};

fn findTrailer(v: []const Value, last_object: usize) Error!Trailer {
    var count: usize = 0;
    var i = v.len;
    while (i >= 8 and i - 8 > last_object and isPathStart(v, i - 8)) : (i -= 8) count += 1;
    // i is now the first path; v[i-1] the count; v[i-7] the mission class.
    if (i < 7 or i - 7 <= last_object) return error.UnexpectedLayout;
    const declared = v[i - 1].asI32() orelse return error.UnexpectedLayout;
    if (declared < 0 or @as(usize, @intCast(declared)) != count) return error.UnexpectedLayout;
    const mission = v[i - 7];
    if (mission.tag != .chars or mission.data.len != 40) return error.UnexpectedLayout;
    return .{ .mission_index = i - 7, .paths_index = i, .path_count = count };
}

const testing = std.testing;

const Builder = struct {
    buf: std.ArrayList(u8) = .empty,

    fn value(b: *Builder, tag: u32, data: []const u8) !void {
        var hdr: [8]u8 = undefined;
        std.mem.writeInt(u32, hdr[0..4], tag, .little);
        std.mem.writeInt(u32, hdr[4..8], @intCast(data.len), .little);
        try b.buf.appendSlice(testing.allocator, &hdr);
        try b.buf.appendSlice(testing.allocator, data);
    }
    fn int(b: *Builder, tag: u32, comptime T: type, v: T) !void {
        var tmp: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &tmp, v, .little);
        try b.value(tag, &tmp);
    }
    fn floats(b: *Builder, tag: u32, vs: []const f32) !void {
        var tmp: [64 * 4]u8 = undefined;
        for (vs, 0..) |f, i| std.mem.writeInt(u32, tmp[i * 4 ..][0..4], @bitCast(f), .little);
        try b.value(tag, tmp[0 .. vs.len * 4]);
    }
    fn chars(b: *Builder, s: []const u8, size: usize) !void {
        var tmp: [128]u8 = @splat(0);
        @memcpy(tmp[0..s.len], s);
        try b.value(2, tmp[0..size]);
    }
    fn object(b: *Builder, odf: []const u8, label: []const u8, x: f32) !void {
        try b.int(3, u16, @intCast(odf.len));
        try b.chars(odf, odf.len);
        try b.int(4, u32, 0x80000001);
        try b.floats(9, &.{ x, 0, 5 });
        try b.int(4, i32, 1);
        try b.chars(label, 40);
        try b.int(8, u32, 0xdead);
        try b.floats(11, &.{ 1, 0, 0, 0, 1, 0, 0, 0, 1, x, 0, 5 });
        try b.floats(5, &.{0.5}); // payload
    }
    fn path(b: *Builder, name: []const u8, pts: []const f32) !void {
        try b.value(0, "\x00\x00\x00\x00");
        try b.int(4, i32, @intCast(name.len));
        try b.chars(name, name.len);
        try b.int(4, i32, @intCast(pts.len / 3));
        try b.floats(9, pts);
        try b.value(0, "\x01\x00\x00\x00");
        try b.floats(5, &.{0.01});
        try b.int(4, i32, 1);
    }
};

test "objects, mission block and paths" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var b: Builder = .{};
    defer b.buf.deinit(testing.allocator);

    try b.buf.appendSlice(testing.allocator, "version [1] =\r\n2173\r\nBinaryMode [1] =\r\ntrue\r\n");
    try b.int(4, i32, 0x454e4f4e);
    try b.int(4, i32, 2); // object count
    try b.object("fdestroy", "fdestroy12", 100);
    try b.object("dlight", "dlight7", 200);
    try b.floats(5, &.{ 1e7, 4000 }); // team state
    try b.chars("EmptyMission", 40);
    try b.int(8, u32, 0);
    try b.chars("", 64);
    try b.chars("", 64);
    try b.value(0, "MP02EYE_MAP_NAME\x00ff");
    try b.int(4, i32, 0);
    try b.int(4, i32, 2); // paths
    try b.path("Camera_1", &.{ 1, 2, 3 });
    try b.path("patrol", &.{ 1, 0, 1, 2, 0, 2 });

    const bzn = try parse(arena_state.allocator(), b.buf.items);
    try testing.expectEqual(@as(u32, 2173), bzn.version);
    try testing.expectEqual(@as(usize, 1), bzn.header.len);
    try testing.expectEqual(@as(usize, 2), bzn.objects.len);
    const o = bzn.findObject("DLIGHT7").?;
    try testing.expectEqualStrings("dlight", o.odf);
    try testing.expectEqual([3]f32{ 200, 0, 5 }, o.position);
    try testing.expectEqual(@as(f32, 200), o.transform[9]);
    try testing.expectEqual(@as(usize, 2), o.payload.len); // 0.5, then the team state
    try testing.expectEqual(@as(usize, 1), bzn.objects[0].payload.len);
    try testing.expectEqualStrings("EmptyMission", bzn.mission_class);
    try testing.expectEqualStrings("MP02EYE_MAP_NAME", bzn.map_name);
    try testing.expectEqual(@as(usize, 2), bzn.findPath("patrol").?.points.len);
    try testing.expectEqual(@as(u32, 1), bzn.paths[0].kind);
}

test "player slots, with and without race" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var b: Builder = .{};
    defer b.buf.deinit(testing.allocator);
    // campaign slot: player / federation / default colour
    try b.int(4, i32, 6);
    try b.value(0, "player");
    try b.int(4, i32, -1);
    try b.int(4, i32, 10);
    try b.value(0, "federation");
    try b.floats(5, &.{-1});
    try b.floats(5, &.{-1});
    try b.floats(5, &.{-1});
    try b.floats(5, &.{-1});
    // display name and colour name
    try b.int(4, i32, 10);
    try b.value(0, "Federation");
    try b.int(4, i32, 4);
    try b.value(0, "gray");
    // skirmish slot: empty race, explicit colour
    try b.value(0, "empty");
    try b.int(4, i32, -1);
    try b.int(4, i32, 0);
    try b.floats(5, &.{1});
    try b.floats(5, &.{0});
    try b.floats(5, &.{0});
    try b.floats(5, &.{1});
    const values = try tokenize(arena_state.allocator(), b.buf.items, 0);
    const slots = try playerSlots(arena_state.allocator(), values);
    try testing.expectEqual(@as(usize, 2), slots.len);
    try testing.expectEqualStrings("federation", slots[0].race);
    try testing.expectEqual(@as(?[3]f32, null), slots[0].colour);
    try testing.expectEqualStrings("Federation", slots[0].name);
    try testing.expectEqualStrings("gray", slots[0].colour_name);
    try testing.expectEqualStrings("", slots[1].race);
    try testing.expectEqual(@as(?[3]f32, .{ 1, 0, 0 }), slots[1].colour);
}

test "player slots with an empty kind keep their place" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var b: Builder = .{};
    defer b.buf.deinit(testing.allocator);
    const slot = struct {
        fn add(bb: *Builder, kind: []const u8, race: []const u8) !void {
            try bb.floats(9, &.{ 6400, 0, 6400 });
            try bb.int(4, i32, @intCast(kind.len));
            if (kind.len > 0) try bb.value(0, kind);
            try bb.int(4, i32, -1);
            try bb.int(4, i32, @intCast(race.len));
            if (race.len > 0) try bb.value(0, race);
            for (0..4) |_| try bb.floats(5, &.{-1});
            try bb.int(4, i32, 0);
            try bb.int(4, i32, 5);
            try bb.value(0, "empty");
        }
    };
    // fed03: empty, the player, two kindless slots, the Borg.
    try slot.add(&b, "empty", "");
    try slot.add(&b, "player", "federation");
    try slot.add(&b, "", "");
    try slot.add(&b, "", "");
    try slot.add(&b, "ai-mission", "borg");
    const values = try tokenize(arena_state.allocator(), b.buf.items, 0);
    const slots = try playerSlots(arena_state.allocator(), values);
    try testing.expectEqual(@as(usize, 5), slots.len);
    try testing.expectEqualStrings("empty", slots[2].kind);
    try testing.expectEqualStrings("ai-mission", slots[4].kind);
    try testing.expectEqualStrings("borg", slots[4].race);
}

test "errors" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectError(error.NotABzn, parse(a, "hello"));
    try testing.expectError(error.TextModeUnsupported, parse(a, "version [1] =\r\n2173\r\nBinaryMode [1] =\r\nfalse\r\n"));
    try testing.expectError(error.Truncated, parse(a, "version [1] =\r\n2173\r\nBinaryMode [1] =\r\ntrue\r\n\x04\x00\x00\x00\x10\x00\x00\x00"));
}

fn ambientIn(header: []const Value) ?[3]f32 {
    var i = header.len;
    while (i > 0) {
        i -= 1;
        if (header[i].data.len != 1 or i + 3 >= header.len) continue;
        var rgb: [3]f32 = undefined;
        for (&rgb, header[i + 1 .. i + 4]) |*c, v| {
            if (v.data.len != 4) return null;
            c.* = @bitCast(std.mem.readInt(u32, v.data[0..4], .little));
        }
        for (rgb) |c| if (!(c >= 0 and c <= 4)) return null;
        return rgb;
    }
    return null;
}

test "team colour indices from the trailing team records" {
    var vals: [1 + team_count * 13]Value = undefined;
    vals[0] = .{ .tag = .byte, .data = "x" };
    var ints: [team_count * 13][4]u8 = undefined;
    for (0..team_count) |t| for (0..13) |k| {
        const i = t * 13 + k;
        const is_int = k == 7 or k == 11 or k == 12;
        std.mem.writeInt(u32, &ints[i], if (k == 11) @intCast(t + 10) else 0, .little);
        vals[1 + i] = .{ .tag = if (is_int) .i32 else .f32, .data = &ints[i] };
    };
    const obj: Object = .{ .odf = "x", .sequence = 0, .position = .{ 0, 0, 0 }, .team = 0, .label = "x", .handle = 0, .transform = @splat(0), .payload = &vals };
    const b: Bzn = .{ .version = 2173, .values = &.{}, .header = &.{}, .objects = &.{obj}, .mission_class = "", .map_name = "", .paths = &.{} };
    const c = b.teamColourIndices().?;
    try testing.expectEqual(@as(i32, 10), c[0]);
    try testing.expectEqual(@as(i32, 18), c[8]);
    try testing.expectEqual(@as(i32, 0), b.teamMapColourIndices().?[8]);
    var short = obj;
    short.payload = vals[0..20];
    const b2: Bzn = .{ .version = 2173, .values = &.{}, .header = &.{}, .objects = &.{short}, .mission_class = "", .map_name = "", .paths = &.{} };
    try testing.expect(b2.teamColourIndices() == null);
}

test ambientIn {
    const r: [4]u8 = std.mem.toBytes(@as(u32, @bitCast(@as(f32, 0.5))));
    const g: [4]u8 = std.mem.toBytes(@as(u32, @bitCast(@as(f32, 0.25))));
    const one = [_]u8{1};
    const header = [_]Value{
        .{ .tag = .f32, .data = &g },
        .{ .tag = .byte, .data = &one },
        .{ .tag = .f32, .data = &r },
        .{ .tag = .f32, .data = &g },
        .{ .tag = .f32, .data = &g },
        .{ .tag = .chars, .data = "name" },
    };
    try std.testing.expectEqual([3]f32{ 0.5, 0.25, 0.25 }, ambientIn(&header).?);
    try std.testing.expectEqual(null, ambientIn(header[2..]));
}
