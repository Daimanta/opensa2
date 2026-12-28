//! Sound: world sounds, announcements and voices.

const std = @import("std");
const sokol = @import("sokol");
const sapp = sokol.app;
const armada = @import("armada");
const render = @import("render");
const math = armada.math;
const sim = armada.sim;
const state = &@import("state.zig").state;
const MapState = @import("state.zig").MapState;
const chatAdd = @import("chat.zig").chatAdd;
const deathOf = @import("effects.zig").deathOf;
const entityPosition = @import("models.zig").entityPosition;
const placedPosition = @import("models.zig").placedPosition;
const project = @import("draw.zig").project;
const toRender = @import("frame.zig").toRender;
const uiString = @import("tooltips.zig").uiString;
const viewProjection = @import("camera.zig").viewProjection;

/// Gain and pan for a sound at a render-space point: quieter with distance
/// from the camera's focus, panned by screen position.
pub fn spatial(p: math.Vec3) struct { gain: f32, pan: f32 } {
    const t = state.camera.target;
    const d = @sqrt((p[0] - t[0]) * (p[0] - t[0]) + (p[2] - t[2]) * (p[2] - t[2]));
    const reach = @max(state.camera.distance * 1.5, 1500);
    const gain = std.math.clamp(1 - d / reach, 0, 1);
    const w = sapp.widthf();
    const h = sapp.heightf();
    const s = project(viewProjection(w, h), p, w, h);
    const pan = if (s) |sp| (sp.x / @max(w, 1)) * 2 - 1 else 0;
    return .{ .gain = gain * gain, .pan = pan * 0.8 };
}

/// Weapon fire and explosions of the last simulation step.
pub fn playWorldSounds(m: *MapState) void {
    const a = if (state.audio) |*x| x else return;
    for (m.world.fired.items) |f| {
        const e = &m.world.entities.items[f.shooter - 1];
        const weapons = e.weapons();
        if (f.mount >= weapons.len) continue;
        const sp = spatial(entityPosition(m, f.shooter - 1));
        a.play(weapons[f.mount].fire_sound, sp.gain * 0.6, sp.pan);
    }
    // A repair ship's beam sounds each time it is fired.
    for (m.world.entities.items, 0..) |*e, i| {
        const mb = (e.object_type orelse continue).mine_beam orelse continue;
        if (mb.sound.len == 0 or m.world.tick == 0 or m.world.mending(e) == null) continue;
        if (!sim.World.beamOn(e, m.world.tick) or sim.World.beamOn(e, m.world.tick - 1)) continue;
        const sp = spatial(entityPosition(m, i));
        a.play(mb.sound, sp.gain * 0.6, sp.pan);
    }
    // Craft::TransporterSimulate (0x4c7d40): every party sent plays
    // transprt.wav at the transporter and at its target.
    for (m.world.parties.items) |p| {
        for ([_]u32{ p.from, p.to }) |id| {
            if (m.world.getConst(id) == null) continue;
            const sp = spatial(entityPosition(m, id - 1));
            a.play("transprt.wav", sp.gain, sp.pan);
        }
    }
    // SalvageProcess, on taking hold of a derelict: ComputerVoice::Say
    // (topic 0x2f, the FerengiArrives event) about it, heard by its owner.
    for (m.world.towed.items) |id| {
        const t = m.world.get(id) orelse continue;
        if (t.team != 1) continue;
        const race = if (t.race().len > 0) t.race() else m.player_race;
        announce("FerengiArrives", t.team, toRender(t.position), race);
    }
    // Species 8472 embryos (Evolver::StartBuild, CancelBuild, FinishBuild):
    // cocoon.wav when the cocoon bursts (done or cancelled), and the
    // owner's ShipUpgradeBegin / Cancelled / Complete voice
    // (ComputerVoice topics 0x5b, 0x5d, 0x5c).
    for (m.world.building.items) |b| {
        const e = m.world.getConst(b.builder) orelse continue;
        const et = e.object_type orelse continue;
        if (!et.evolver) continue;
        const race = if (e.race().len > 0) e.race() else m.player_race;
        const sp = spatial(toRender(e.position));
        switch (b.kind) {
            .embryo_begin => announce("ShipUpgradeBegin", e.team, toRender(e.position), race),
            .embryo_cancel => {
                a.play("cocoon.wav", sp.gain, sp.pan);
                announce("ShipUpgradeCancelled", e.team, toRender(e.position), race);
            },
            .produced => {
                a.play("cocoon.wav", sp.gain, sp.pan);
                announce("ShipUpgradeComplete", e.team, toRender(e.position), race);
            },
            else => {},
        }
    }
    // Crafts are heard when their death sequence ends (explode); other
    // objects when they go.
    while (state.heard_destroyed < m.world.destroyed.items.len) : (state.heard_destroyed += 1) {
        const id = m.world.destroyed.items[state.heard_destroyed];
        if (deathOf(id - 1) != null) continue;
        for (m.placed.items) |*p| if (p.entity == id - 1) {
            if (p.model.fireball) |fb| {
                const sp = spatial(placedPosition(p));
                a.play(fb.sound, sp.gain, sp.pan);
            }
            break;
        };
    }
    for (state.explode_sounds.items) |es| {
        const sp = spatial(es.at);
        a.play(es.sound, sp.gain, sp.pan);
    }
    state.explode_sounds.clearRetainingCapacity();
}

/// Producer::StartBuild's announcements (ComputerVoice::Say): the
/// player's builds that could not start for want of a resource play the
/// race's Insufficient* event and add its text to the chat display, at
/// most once per the event's TriggerInterval (GameEvent::TriggerEvent).
pub fn announceShortfalls(m: *MapState) void {
    for (m.world.shortfalls.items) |sf| {
        if (sf.team != 1) continue;
        const race = m.player_race;
        const event: []const u8 = switch (sf.what) {
            .dilithium => "InsufficientDilithium",
            .crew => "InsufficientCrew",
            .latinum => "InsufficientLatinum",
            .metal => "InsufficientMetal",
            .biomatter => "InsufficientBiomatter",
            // Race::GetInsufficentOfficerEventId.
            .officers => if (std.mem.eql(u8, race, "borg")) "InsufficientBorgOfficers" else if (std.mem.eql(u8, race, "romulan")) "InsufficientRomOfficers" else if (std.mem.eql(u8, race, "klingon")) "InsufficientKlingOfficers" else if (std.mem.eql(u8, race, "cardassian")) "InsufficientCardOfficers" else if (std.mem.eql(u8, race, "species8472")) "InsufficientSpeciesOfficers" else "InsufficientFedOfficers",
        };
        gameEvent(event, race);
    }
}

/// Triggers events.dat `event` for the player: its sound and its text in
/// the chat display, unless it triggered less than its TriggerInterval
/// ago.
pub fn gameEvent(event: []const u8, race: []const u8) void {
    announce(event, 1, null, race);
}

/// GameEvent::TriggerEvent (0x4799a0) for events.dat `event` about
/// something of `team` at render point `at`: heard only by that team's
/// player unless the event is `Global`; not again within its
/// TriggerInterval; plays the race's sound, adds the minimap `Marker`,
/// the chat text and, with `SaveLocation`, the place Space jumps to.
pub fn announce(event: []const u8, team: i32, at: ?math.Vec3, race: []const u8) void {
    const a = if (state.audio) |*x| x else return;
    const info = a.eventInfo(event);
    if (team != 1 and !info.global) return;
    const now = @as(f64, state.time);
    if (state.event_times.get(event)) |last| if (now - last < info.interval) return;
    state.event_times.put(state.gpa, event, now) catch {};
    a.playEvent(event, race, 1);
    if (at) |p| {
        if (info.marker) |mk| addMessageMark(p, mk);
        if (info.save_location) saveEventLocation(p);
    }
    if (info.text.len > 0) chatAdd(uiString(info.text, info.text), .{ 0, 1, 0, 1 });
}

/// The sim's ComputerVoice announcements (World.announcements), drained
/// each frame. They speak in the race of the object they are about (the
/// team's race when none).
pub fn playAnnouncements(m: *MapState) void {
    defer m.world.announcements.clearRetainingCapacity();
    for (m.world.announcements.items) |an| {
        var race: []const u8 = if (an.team == 1) m.player_race else "";
        if (an.entity != 0) if (m.world.getConst(an.entity)) |e| {
            const r = e.race();
            if (r.len > 0) race = r;
        };
        if (race.len == 0) race = teamRaceName(m, an.team);
        announce(@tagName(an.topic), an.team, toRender(an.at), race);
    }
}

pub fn teamRaceName(m: *const MapState, team: i32) []const u8 {
    if (team >= 0 and team < sim.economy.max_teams) {
        const r = m.world.team_race[@intCast(team)];
        if (r < sim.race_names.len) return sim.race_names[r];
    }
    return m.player_race;
}

/// MessageMark (0x4e91b0 update, 0x4ea560 render): a circle of `radius`
/// pixels round the place on the minimap, one pixel smaller every
/// `shrink` seconds; back to full size until `time` is up.
pub const MessageMark = struct {
    at: math.Vec3,
    shrink: f32,
    timer: f32 = 0,
    left: f32,
    radius: f32,
    current: f32,
    colour: [3]f32,
};

pub fn addMessageMark(at: math.Vec3, mk: render.audio.Audio.Marker) void {
    if (state.mark_count == state.marks.len) {
        std.mem.copyForwards(MessageMark, state.marks[0 .. state.marks.len - 1], state.marks[1..]);
        state.mark_count -= 1;
    }
    state.marks[state.mark_count] = .{ .at = at, .shrink = @max(mk.shrink, 0.001), .left = mk.time, .radius = mk.radius, .current = mk.radius, .colour = mk.colour };
    state.mark_count += 1;
}

/// GameEvent::mSaveLocation (0x479760): newest first, at most four; the
/// next Space goes to the newest.
pub fn saveEventLocation(at: math.Vec3) void {
    std.mem.copyBackwards(math.Vec3, state.event_locations[1..], state.event_locations[0 .. state.event_locations.len - 1]);
    state.event_locations[0] = at;
    state.event_location_count = @min(state.event_location_count + 1, state.event_locations.len);
    state.event_next = 0;
}

/// A unit's voice response (events.dat), for team-1 units, in its current
/// race (GameEvent::TriggerEvent with no race takes the object's
/// [+0xfc], which capture swaps): a captured ship speaks for its captors.
pub fn voice(m: *MapState, placed_index: usize, kind: enum { select, move, attack, mend_ship, mend_station }) void {
    const a = if (state.audio) |*x| x else return;
    const e = &m.world.entities.items[m.placed.items[placed_index].entity];
    if (e.team != 1) return;
    const t = e.object_type orelse return;
    const event = switch (kind) {
        .select => t.event_select,
        .move => t.event_move,
        .attack => t.event_attack,
        .mend_ship => t.event_mend_ship,
        .mend_station => t.event_mend_station,
    };
    a.playEvent(event, if (e.race().len > 0) e.race() else m.player_race, 0.9);
}
