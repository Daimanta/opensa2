//! The Load Game and Save Game screens (LoadGameDlgProc 0x5d48c0,
//! SaveGameDlgProc 0x5d9320), as docs/re/savegame.md describes them: the
//! LoadSaveBG background, a list of saves as middleLong buttons with a
//! scroll bar, Previous / Load or Save / Delete at the bottom, and on the
//! Save screen a name field. Saves are opensa2's own (armada.savefile).

const std = @import("std");
const screen = @import("screen.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const armada = @import("armada");
const render = @import("render");
const ui = render.ui;
const single = @import("single.zig");
const savefile = armada.savefile;

pub const Mode = enum { load, save };

const size_20 = 16;
const size_16 = 13;
const button_size = 13;
const title_text: [4]f32 = .{ 1, 1, 1, 1 };
const button_text: [4]f32 = .{ 0x9d.0 / 255.0, 0xa1.0 / 255.0, 0xa6.0 / 255.0, 1 };
const grey_text: [4]f32 = .{ 0x59.0 / 255.0, 0x59.0 / 255.0, 0x59.0 / 255.0, 1 };
const field_text: [4]f32 = .{ 1, 1, 1, 1 };

const title: ui.Rect = .{ .x = 345, .y = 12, .w = 178, .h = 20 };
const previous: ui.Rect = .{ .x = 30, .y = 568, .w = 150, .h = 22 };
const action: ui.Rect = .{ .x = 314, .y = 568, .w = 172, .h = 22 };
const delete: ui.Rect = .{ .x = 620, .y = 568, .w = 150, .h = 22 };
const scroll_up: ui.Rect = .{ .x = 769, .y = 49, .w = 24, .h = 16 };
const scroll_down: ui.Rect = .{ .x = 769, .y = 536, .w = 24, .h = 16 };
const track: ui.Rect = .{ .x = 769, .y = 65, .w = 24, .h = 473 };
const row_x = 79;
const row_y = 61;
const row_w = 641;
const row_h = 30;
/// The name field (Save): its bitmap, and the edit control inside it.
const field_at: [2]f32 = .{ 154, 497 };
const field: ui.Rect = .{ .x = 161, .y = 504, .w = 476, .h = 28 };
const max_name = 40;
/// The Yes/No and message boxes (do_yesNo, do_oneButton): Dlg2ButtBG.
const popup: ui.Rect = .{ .x = 210, .y = 205, .w = 380, .h = 190 };
const popup_yes: ui.Rect = .{ .x = popup.x + 26, .y = popup.y + 153, .w = 106, .h = 29 };
const popup_no: ui.Rect = .{ .x = popup.x + 250, .y = popup.y + 153, .w = 106, .h = 29 };
/// The one-button box (OneButtonDlgProc 0x5d7730): 359 x 132 at (220,
/// 234), CRCCHECKING.bmp, the title across its top (0, 4), the message
/// centred and word-wrapped in (10, 32, 329 x 68), OK as launchSMALL at
/// (107, 106, 145 x 22).
const note: ui.Rect = .{ .x = 220, .y = 234, .w = 359, .h = 132 };
const note_title: ui.Rect = .{ .x = note.x, .y = note.y + 4, .w = 359, .h = 14 };
const note_text: ui.Rect = .{ .x = note.x + 10, .y = note.y + 32, .w = 329, .h = 68 };
const popup_ok: ui.Rect = .{ .x = note.x + 107, .y = note.y + 106, .w = 145, .h = 22 };

fn rows(mode: Mode) usize {
    return switch (mode) {
        .load => 12,
        .save => 10,
    };
}

fn rowStep(mode: Mode) f32 {
    return switch (mode) {
        .load => 40,
        .save => 45,
    };
}

const Bitmap = enum {
    background,
    left,
    left_over,
    left_down,
    middle,
    middle_over,
    middle_down,
    right,
    right_over,
    right_down,
    top,
    top_over,
    top_down,
    bottom,
    bottom_over,
    bottom_down,
    tab,
    long,
    long_over,
    long_down,
    field,
    dlg,
    dlg_over,
    dlg_down,
    dlg_bg,
    note_bg,
    launch,
    launch_over,
    launch_down,
};
const bitmap_paths = [_][]const u8{
    "Backgrounds/LoadSaveBG.bmp",
    "SharedButtons/leftButton.bmp",
    "SharedButtons/leftButton_high.BMP",
    "SharedButtons/leftButtonH.bmp",
    "SharedButtons/middleButton.bmp",
    "SharedButtons/middleButton_high.BMP",
    "SharedButtons/middleButtonH.bmp",
    "SharedButtons/rightButton.bmp",
    "SharedButtons/rightButton_high.BMP",
    "SharedButtons/rightButtonH.bmp",
    "SharedButtons/scrollTop.bmp",
    "SharedButtons/scrollTop_high.BMP",
    "SharedButtons/scrollTopH.bmp",
    "SharedButtons/scrollBot.bmp",
    "SharedButtons/scrollBot_high.BMP",
    "SharedButtons/scrollBotH.bmp",
    "SharedButtons/scrollTab.bmp",
    "SharedButtons/middleLong.bmp",
    "SharedButtons/middleLong_high.BMP",
    "SharedButtons/middleLongH.bmp",
    "SharedButtons/EditField.bmp",
    "SharedButtons/dlg2Button.bmp",
    "SharedButtons/dlg2Button_high.BMP",
    "SharedButtons/dlg2ButtonH.bmp",
    "Backgrounds/Dlg2ButtBG.bmp",
    "multiconnect/CRCCHECKING.bmp",
    "multiconnect/launchSMALL.bmp",
    "multiconnect/launchSMALL_high.BMP",
    "multiconnect/launchhilitSMALL.bmp",
};

const Button = union(enum) { previous, action, delete, up, down, row: usize, yes, no, ok };

/// A question or message over the screen.
const Popup = enum { overwrite, delete, abort, saved, save_failed };

pub const Result = union(enum) {
    none,
    close,
    /// Load this file (in the save folder).
    load: []const u8,
    /// Save to this file (in the save folder) with this description; call
    /// `saved` with the outcome.
    save: struct { file: []const u8, description: []const u8 },
};

pub const SaveLoad = struct {
    gpa: Allocator,
    io: Io,
    mode: Mode,
    arena: std.heap.ArenaAllocator,
    list_arena: std.heap.ArenaAllocator,
    index: armada.textures.TextureIndex,
    hud: render.hud.Hud,
    labels: armada.labelmap.LabelMap = .{},
    bitmaps: [bitmap_paths.len]?ui.Texture = @splat(null),
    /// The save folder (in the opensa2 folder); null when there is none.
    dir: ?Io.Dir = null,
    entries: []savefile.Entry = &.{},
    /// First row shown, and the selected entry.
    top: usize = 0,
    selected: ?usize = null,
    name: [max_name]u8 = undefined,
    name_len: usize = 0,
    /// Loading over a running game asks first (abort_mission_popup).
    in_game: bool = false,
    popup: ?Popup = null,
    hover: ?Button = null,
    pressed: ?Button = null,
    audio: ?*render.audio.Audio = null,
    button_gain: f32 = 1,
    file_buf: [32]u8 = undefined,

    /// `user_dir`: the opensa2 folder; `default_name`: the Save screen's
    /// starting name (the mission's name).
    pub fn init(self: *SaveLoad, gpa: Allocator, io: Io, install_dir: Io.Dir, user_dir: ?Io.Dir, mode: Mode, default_name: []const u8) !void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .mode = mode,
            .arena = .init(gpa),
            .list_arena = .init(gpa),
            .index = try armada.textures.TextureIndex.open(gpa, io, install_dir),
            .hud = undefined,
        };
        errdefer {
            self.index.deinit(io);
            self.arena.deinit();
            self.list_arena.deinit();
        }
        self.hud = try render.hud.Hud.init(gpa, io, install_dir, &self.index, "federation");
        const a = self.arena.allocator();
        if (install_dir.readFileAlloc(io, "label.map", a, .limited(4 * 1024 * 1024))) |src| {
            self.labels = try armada.labelmap.parse(a, src);
        } else |_| {}
        // SaveFileInfo::EnsureSaveDirectory.
        if (user_dir) |u| self.dir = u.createDirPathOpen(io, savefile.folder, .{ .open_options = .{ .iterate = true } }) catch null;
        self.name_len = @min(default_name.len, max_name);
        @memcpy(self.name[0..self.name_len], default_name[0..self.name_len]);
        self.refresh();
        var bitmaps = armada.files.openDir(io, install_dir, "bitmaps") catch return;
        defer bitmaps.close(io);
        for (bitmap_paths, 0..) |path, i| self.bitmaps[i] = single.loadKeyed(gpa, io, bitmaps, path);
    }

    pub fn deinit(self: *SaveLoad) void {
        for (&self.bitmaps) |*b| if (b.*) |t| t.deinit();
        if (self.dir) |d| d.close(self.io);
        self.hud.deinit();
        self.index.deinit(self.io);
        self.list_arena.deinit();
        self.arena.deinit();
    }

    /// Reads the folder again (SaveFileInfo::GetFileList).
    pub fn refresh(self: *SaveLoad) void {
        _ = self.list_arena.reset(.retain_capacity);
        self.entries = &.{};
        const d = self.dir orelse return;
        self.entries = savefile.list(self.io, d, self.list_arena.allocator()) catch &.{};
        if (self.selected) |s| if (s >= self.entries.len) {
            self.selected = null;
        };
        self.top = @min(self.top, self.entries.len -| rows(self.mode));
    }

    /// The outcome of a save the shell made (save_game_success /
    /// save_game_failure in a one-button box).
    pub fn saved(self: *SaveLoad, ok: bool) void {
        self.refresh();
        self.popup = if (ok) .saved else .save_failed;
    }

    fn bitmap(self: *SaveLoad, b: Bitmap) ?*const ui.Texture {
        if (self.bitmaps[@backingInt(b)]) |*t| return t;
        return null;
    }

    fn label(self: *const SaveLoad, sec: []const u8, key: []const u8) []const u8 {
        return self.labels.get(sec, key);
    }

    fn sectionName(self: *const SaveLoad) []const u8 {
        return switch (self.mode) {
            .load => "load_game",
            .save => "save_game",
        };
    }

    fn rowRect(self: *const SaveLoad, i: usize) ui.Rect {
        return .{ .x = row_x, .y = row_y + @as(f32, @floatFromInt(i)) * rowStep(self.mode), .w = row_w, .h = row_h };
    }

    fn buttonAt(self: *const SaveLoad, x: f32, y: f32) ?Button {
        if (self.popup) |p| {
            switch (p) {
                .saved, .save_failed => if (popup_ok.contains(x, y)) return .ok,
                else => {
                    if (popup_yes.contains(x, y)) return .yes;
                    if (popup_no.contains(x, y)) return .no;
                },
            }
            return null;
        }
        if (previous.contains(x, y)) return .previous;
        if (action.contains(x, y)) return .action;
        if (delete.contains(x, y)) return .delete;
        if (scroll_up.contains(x, y)) return .up;
        if (scroll_down.contains(x, y)) return .down;
        for (0..rows(self.mode)) |i| {
            const e = self.top + i;
            if (e < self.entries.len and self.rowRect(i).contains(x, y)) return .{ .row = e };
        }
        return null;
    }

    fn play(self: *SaveLoad, name: []const u8) void {
        if (self.audio) |a| a.playTagged(name, self.button_gain, 0, -1);
    }

    pub fn mouseMove(self: *SaveLoad, x: f32, y: f32) void {
        const was = self.hover;
        self.hover = self.buttonAt(x, y);
        if (self.hover) |h| if (was == null or !std.meta.eql(was.?, h)) self.play("cornron.wav");
    }

    pub fn mouseDown(self: *SaveLoad, x: f32, y: f32) void {
        self.pressed = self.buttonAt(x, y) orelse return;
        self.play("cornrclk.wav");
    }

    pub fn mouseUp(self: *SaveLoad, x: f32, y: f32) Result {
        const p = self.pressed orelse return .none;
        self.pressed = null;
        const at = self.buttonAt(x, y) orelse return .none;
        if (!std.meta.eql(at, p)) return .none;
        switch (p) {
            .previous => return .close,
            .up => self.scrollBy(-1),
            .down => self.scrollBy(1),
            .row => |e| self.selected = e,
            .delete => if (self.selected != null) {
                self.popup = .delete;
            },
            .action => switch (self.mode) {
                .load => if (self.selected) |s| {
                    if (self.entries[s].header == null) return .none;
                    if (self.in_game) {
                        self.popup = .abort;
                    } else return .{ .load = self.entries[s].name };
                },
                .save => if (self.selected != null) {
                    self.popup = .overwrite;
                } else return self.saveResult(null),
            },
            .yes => {
                const q = self.popup.?;
                self.popup = null;
                switch (q) {
                    .overwrite => return self.saveResult(self.selected),
                    .delete => self.deleteSelected(),
                    .abort => if (self.selected) |s| return .{ .load = self.entries[s].name },
                    else => {},
                }
            },
            .no, .ok => self.popup = null,
        }
        return .none;
    }

    fn saveResult(self: *SaveLoad, over: ?usize) Result {
        const file = if (over) |s| self.entries[s].name else savefile.nextFreeName(self.entries, &self.file_buf);
        return .{ .save = .{ .file = file, .description = self.name[0..self.name_len] } };
    }

    fn deleteSelected(self: *SaveLoad) void {
        const s = self.selected orelse return;
        const d = self.dir orelse return;
        d.deleteFile(self.io, self.entries[s].name) catch |err|
            std.debug.print("opensa2: cannot delete {s} ({t})\n", .{ self.entries[s].name, err });
        self.selected = null;
        self.refresh();
    }

    pub fn scrollBy(self: *SaveLoad, n: i32) void {
        const max_top = self.entries.len -| rows(self.mode);
        self.top = @intCast(std.math.clamp(@as(i64, @intCast(self.top)) + n, 0, @as(i64, @intCast(max_top))));
    }

    /// Typing into the name field (Save).
    pub fn char(self: *SaveLoad, c: u32) void {
        if (self.mode != .save or self.popup != null) return;
        if (c < 32 or c > 126 or self.name_len >= max_name) return;
        self.name[self.name_len] = @intCast(c);
        self.name_len += 1;
    }

    pub fn backspace(self: *SaveLoad) void {
        if (self.mode != .save or self.popup != null) return;
        self.name_len -|= 1;
    }

    /// Escape: closes a box, else the screen.
    pub fn wheel(self: *SaveLoad, _: f32, dy: f32) void {
        self.scrollBy(screen.rows(dy));
    }

    /// Escape: back; Backspace edits the name; the arrows scroll.
    pub fn keyDown(self: *SaveLoad, k: screen.Key) Result {
        switch (k.code) {
            .escape => if (!k.repeat) return self.back(),
            .backspace => self.backspace(),
            .up => self.scrollBy(-1),
            .down => self.scrollBy(1),
            else => {},
        }
        return .none;
    }

    pub fn back(self: *SaveLoad) Result {
        if (self.popup != null) {
            self.popup = null;
            return .none;
        }
        return .close;
    }

    fn isOver(self: *const SaveLoad, b: Button) bool {
        return if (self.hover) |h| std.meta.eql(h, b) else false;
    }

    fn isDown(self: *const SaveLoad, b: Button) bool {
        return self.isOver(b) and if (self.pressed) |p| std.meta.eql(p, b) else false;
    }

    fn drawButton(self: *SaveLoad, u: *const ui.Ui, r: ui.Rect, b: Button, normal: Bitmap, text: []const u8, enabled: bool) void {
        const base = @backingInt(normal);
        const k: u8 = if (!enabled) 0 else if (self.isDown(b)) 2 else if (self.isOver(b)) 1 else 0;
        const bm: Bitmap = @fromBackingInt(@intCast(base + k));
        if (self.bitmap(bm)) |t| u.draw(t, r, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        if (text.len > 0) self.hud.textCentered(u, button_size, r, if (enabled) button_text else grey_text, text);
    }

    /// A row's text: the description and the date (single player), a
    /// type label, or game_type_unloadable.
    fn rowText(self: *SaveLoad, e: savefile.Entry, buf: []u8) []const u8 {
        const h = e.header orelse return self.label("save_game", "game_type_unloadable");
        var tb: [32]u8 = undefined;
        const when = savefile.formatTime(&tb, h.time);
        return switch (h.kind) {
            .single => std.fmt.bufPrint(buf, "{s} {s}", .{ h.description, when }) catch h.description,
            .instant_action => std.fmt.bufPrint(buf, "{s} {s}", .{ self.label("save_game", "game_type_instant_action"), when }) catch "",
            .multiplayer => std.fmt.bufPrint(buf, "{s} {s}", .{ self.label("save_game", "game_type_multiplayer"), when }) catch "",
            .replay => std.fmt.bufPrint(buf, "{s} {s}", .{ self.label("save_game", "game_type_replay"), when }) catch "",
            _ => self.label("save_game", "game_type_unloadable"),
        };
    }

    pub fn draw(self: *SaveLoad, u: *const ui.Ui, _: screen.Frame) void {
        const sec = self.sectionName();
        if (self.bitmap(.background)) |t| u.drawAt(t, 0, 0);
        self.hud.textCentered(u, size_20, title, title_text, self.label(sec, "title"));
        // The list.
        var buf: [160]u8 = undefined;
        for (0..rows(self.mode)) |i| {
            const r = self.rowRect(i);
            const e = self.top + i;
            if (e >= self.entries.len) {
                if (self.bitmap(.long)) |t| u.draw(t, r, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
                continue;
            }
            const b: Button = .{ .row = e };
            // The RadioBox keeps the selected row pressed.
            const bm: Bitmap = if (self.selected == e or self.isDown(b)) .long_down else if (self.isOver(b)) .long_over else .long;
            if (self.bitmap(bm)) |t| u.draw(t, r, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
            self.hud.textCentered(u, button_size, r, button_text, self.rowText(self.entries[e], &buf));
        }
        // The scroll bar.
        self.drawButton(u, scroll_up, .up, .top, "", true);
        self.drawButton(u, scroll_down, .down, .bottom, "", true);
        const n = rows(self.mode);
        if (self.entries.len > n) if (self.bitmap(.tab)) |t| {
            const f = @as(f32, @floatFromInt(self.top)) / @as(f32, @floatFromInt(self.entries.len - n));
            const th = @min(t.height, track.h);
            u.draw(t, .{ .x = track.x, .y = track.y + f * (track.h - th), .w = track.w, .h = th }, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
        };
        // The name field.
        if (self.mode == .save) {
            if (self.bitmap(.field)) |t| u.drawAt(t, field_at[0], field_at[1]);
            const text = self.name[0..self.name_len];
            self.hud.text(u, size_16, field.x + 4, field.y + (field.h - size_16) / 2, field_text, text);
            // The caret.
            const cx = field.x + 4 + self.hud.textWidth(size_16, text) + 1;
            u.draw(&self.hud.white, .{ .x = cx, .y = field.y + 6, .w = 1, .h = field.h - 12 }, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, field_text);
        }
        // The buttons.
        const can_act = switch (self.mode) {
            .load => if (self.selected) |s| self.entries[s].header != null else false,
            .save => self.name_len > 0,
        };
        self.drawButton(u, previous, .previous, .left, self.label(sec, "previous_menu"), true);
        self.drawButton(u, action, .action, .middle, self.label(sec, if (self.mode == .load) "load_game_text" else "save_game_text"), can_act);
        self.drawButton(u, delete, .delete, .right, self.label(sec, "delete_game"), self.selected != null);
        if (self.popup) |p| self.drawPopup(u, p);
    }

    fn drawPopup(self: *SaveLoad, u: *const ui.Ui, p: Popup) void {
        switch (p) {
            .saved, .save_failed => {
                if (self.bitmap(.note_bg)) |t| u.draw(t, note, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
                self.hud.textCentered(u, size_16, note_title, title_text, self.label("save_game", "save_game_text"));
                const msg = self.label("save_game", if (p == .saved) "save_game_success" else "save_game_failure");
                // Vertically centred in its box, as one or more lines.
                self.drawWrapped(u, note_text, msg);
                self.drawButton(u, popup_ok, .ok, .launch, self.label("save_game", "ok_button"), true);
            },
            else => {
                if (self.bitmap(.dlg_bg)) |t| u.draw(t, popup, .{ .x = 0, .y = 0, .w = t.width, .h = t.height }, .{ 1, 1, 1, 1 });
                const sec = switch (p) {
                    .overwrite => "save_over",
                    .delete => "delete_game",
                    else => "abort_mission_popup",
                };
                self.hud.textCentered(u, size_16, .{ .x = popup.x + 45, .y = popup.y + 4, .w = 156, .h = 10 }, title_text, self.label(sec, "warning"));
                self.drawWrapped(u, .{ .x = popup.x, .y = popup.y + 21, .w = 359, .h = 64 }, self.label(sec, "message"));
                self.drawButton(u, popup_yes, .yes, .dlg, self.label(sec, "ok_button"), true);
                self.drawButton(u, popup_no, .no, .dlg, self.label(sec, "cancel_button"), true);
            },
        }
    }

    /// Centred, word-wrapped white text in `r`.
    fn drawWrapped(self: *SaveLoad, u: *const ui.Ui, r: ui.Rect, text: []const u8) void {
        // The label is centred both ways in its box (TextLabel's default
        // format 0x2125: DT_CENTER | DT_VCENTER | DT_SINGLELINE); text too
        // wide for one line wraps, the lines still centred as a block.
        const step = size_16 + 4;
        var lines: f32 = 0;
        var y = r.y;
        for (0..2) |pass| {
            if (pass == 1) y = r.y + @max((r.h - (lines * step - 4)) / 2, 0);
            var rest = std.mem.trim(u8, text, " ");
            while (rest.len > 0) {
                var end: usize = 0;
                var i: usize = 0;
                while (i <= rest.len) : (i += 1) {
                    if (i == rest.len or rest[i] == ' ') {
                        if (end > 0 and self.hud.textWidth(size_16, rest[0..i]) > r.w) break;
                        end = i;
                    }
                }
                if (end == 0) end = rest.len;
                const line = rest[0..end];
                if (pass == 0) {
                    lines += 1;
                } else {
                    self.hud.text(u, size_16, r.x + (r.w - self.hud.textWidth(size_16, line)) / 2, y, title_text, line);
                    y += step;
                }
                rest = std.mem.trimStart(u8, rest[end..], " ");
            }
        }
    }
};
