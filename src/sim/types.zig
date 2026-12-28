//! Object types: what the simulation needs from an ODF (with its includes
//! resolved), loaded once per ODF name and shared by every object of it.
//!
//! Strings point into the ODF database, which must outlive the table.

const std = @import("std");
const Allocator = std.mem.Allocator;
const odf = @import("../formats/odf.zig");
pub const Sizes = @import("sizes.zig").Sizes;

/// Broad category, from the ODF's `ship = 1` flag or its `classLabel`.
pub const Kind = enum {
    ship,
    starbase,
    shipyard,
    mining,
    research,
    sensor,
    trading_station,
    /// Any other building (turrets, special stations, ...).
    station,
    planet,
    asteroid,
    nebula,
    wormhole,
    black_hole,
    background,
    /// A colonised planet's shield (PlanetShieldClass): built at the
    /// planet, it is no object of its own.
    planet_shield,
    other,

    pub fn fromClassLabel(label: []const u8) Kind {
        const map = [_]struct { []const u8, Kind }{
            .{ "starbase", .starbase },               .{ "shipyard", .shipyard },
            .{ "mining", .mining },                   .{ "p_mining", .mining },
            .{ "research", .research },               .{ "sensor", .sensor },
            .{ "trading_station", .trading_station }, .{ "planet", .planet },
            .{ "planet_obj", .planet },               .{ "asteroid", .asteroid },
            .{ "asteroidfield", .asteroid },          .{ "nebula_obj", .nebula },
            .{ "wormhole_obj", .wormhole },           .{ "blackhole_obj", .black_hole },
            .{ "background_obj", .background },       .{ "planet_shield", .planet_shield },
        };
        for (map) |m| if (std.ascii.eqlIgnoreCase(label, m[0])) return m[1];
        return .other;
    }
};

pub const Welding = struct {
    sprite: []const u8 = "xspark",
    speed: f32 = 1,
    anim_speed: f32 = 4,
    radius: f32 = 1,
};

/// ConstructionRigClass (ctor 0x4a8130, defaults 0x4a8070):
/// `numberOfWorkerBees` (6), `workerBeeName` (fbee) the bee model,
/// `workerBeeHardpoints` where they leave from, `weldingBeamSprite`
/// (phaser), `weldingBeamWidth` (1) and `timeWelding` seconds at a spot.
pub const WorkerBees = struct {
    count: u8 = 6,
    model: []const u8 = "fbee",
    hardpoints: []const []const u8 = &.{},
    beam_sprite: []const u8 = "phaser",
    beam_width: f32 = 1,
    time_welding: f32 = 1,
};

fn workerBees(arena: Allocator, obj: anytype) WorkerBees {
    var b: WorkerBees = .{};
    const trim = "\" \t";
    if (obj.getFloat("numberOfWorkerBees")) |n| b.count = @intFromFloat(std.math.clamp(n, 0, 32));
    if (obj.getString("workerBeeName")) |s| b.model = std.mem.trim(u8, s, trim);
    if (obj.getString("weldingBeamSprite")) |s| b.beam_sprite = std.mem.trim(u8, s, trim);
    b.beam_width = obj.getFloat("weldingBeamWidth") orelse b.beam_width;
    b.time_welding = obj.getFloat("timeWelding") orelse b.time_welding;
    const toks = obj.getList("workerBeeHardpoints");
    if (toks.len > 0) {
        const names = arena.alloc([]const u8, toks.len) catch return b;
        for (toks, names) |t, *n| n.* = std.mem.trim(u8, t.text, trim);
        b.hardpoints = names;
    }
    return b;
}

pub const Costs = struct {
    officers: f32 = 0,
    crew: f32 = 0,
    dilithium: f32 = 0,
    metal: f32 = 0,
    latinum: f32 = 0,
    biomatter: f32 = 0,
};

/// Subsystem hit points, in the order the ODF keys are listed.
pub const Subsystem = enum { engines, life_support, weapons, shield_generator, sensors };
const subsystem_keys = [_][]const u8{ "enginesHitPoints", "lifeSupportHitPoints", "weaponsHitPoints", "shieldGeneratorHitPoints", "sensorsHitPoints" };
const repair_keys = [_][]const u8{ "enginesRepairTime", "lifeSupportRepairTime", "weaponsRepairTime", "shieldGeneratorRepairTime", "sensorsRepairTime" };

/// Where a hit lands once the shields are down; chances from the
/// `<part>HitPercent` keys (craft.odf: hull 57, crew 8.5, subsystems 5-8.5).
pub const HitTarget = enum { hull, engines, life_support, weapons, shield_generator, sensors, crew };
const crew_loss_keys = [_][]const u8{ "enginesCrewLoss", "lifeSupportCrewLoss", "weaponsCrewLoss", "shieldGeneratorCrewLoss", "sensorsCrewLoss" };
const target_hardpoint_keys = [_][]const u8{ "enginesTargetHardpoints", "lifeSupportTargetHardpoints", "weaponsTargetHardpoints", "shieldGeneratorTargetHardpoints", "sensorsTargetHardpoints", "criticalTargetHardpoints", "hullTargetHardpoints" };
const hit_keys = [_][]const u8{ "hullHitPercent", "enginesHitPercent", "lifeSupportHitPercent", "weaponsHitPercent", "shieldGeneratorHitPercent", "sensorsHitPercent", "crewHitPercent" };

/// Movement capability from the physics ODF.
pub const Movement = struct {
    max_speed: f32 = 0,
    /// Speed when warping (`warpSpeed`); 0 = cannot warp.
    warp_speed: f32 = 0,
    /// `combatSpeed` (CraftClass +0x3e8; cCraftControl +0x4): what queues
    /// move a ship at (x 2.5). 0: as `max_speed`.
    combat_speed: f32 = 0,
    /// Fraction of max speed gained per second.
    accel: f32 = 1,
    /// Radians per second.
    turn_rate: f32 = 1,
    /// Pitching (SmoothParameterSet: `pitchOmega` +0x14, radians a second,
    /// 0: as turn_rate; `pitchOmegaFractionAtRest` +0x28, the part of it
    /// when not moving; `pitchDefault` +0x30, the pitch with nowhere to
    /// climb to).
    pitch_omega: f32 = 0,
    pitch_rest: f32 = 1,
    pitch_default: f32 = 0,

    pub fn canMove(self: Movement) bool {
        return self.max_speed > 0;
    }
};

/// A weapon mount: the `weaponN` ODF (launcher/cannon) with its ordnance
/// (`ordName`). Only ordinary weapons are loaded: ones whose ordnance costs
/// special energy are special weapons, used on command (not yet).
pub const Weapon = struct {
    odf: []const u8,
    name: []const u8 = "",
    class_label: []const u8 = "",
    range: f32 = 0,
    /// Seconds between shots.
    shot_delay: f32 = 1,
    /// Half-angle in radians either side of the heading; null = any
    /// direction. (`fireArc` with `restrictFireArc = 1`; assumed half-angle.)
    fire_arc: ?f32 = null,
    /// `hitChance` (a cLookup: a default, then `"<odf>" chance` pairs
    /// for particular target classes).
    hit_chance: f32 = 1,
    hit_chances: []const TargetChance = &.{},
    /// Added to the hit chance in proportion to how fast the target
    /// moves (`toHitImpulseModifier`) or how nearly it stands still
    /// (`toHitStopModifier`).
    target_moving_modifier: f32 = 0,
    target_stopped_modifier: f32 = 0,
    /// The same for the shooter (`impulseToHitModifier`,
    /// `stopToHitModifier`).
    shooter_moving_modifier: f32 = 0,
    shooter_stopped_modifier: f32 = 0,
    /// Hardpoints in `weaponHardpointsN`: where shots can come from.
    hardpoints: u8 = 1,
    hardpoint_names: []const []const u8 = &.{},
    /// Sound when it fires (`fireSound`).
    fire_sound: []const u8 = "",
    ordnance: Ordnance = .{},
};

/// A shockwave explosion (ShockwaveExplosionClass, `shockwavexplode`):
/// a ring growing at 2 x `rate` a second until `radius` (the ordnance's
/// `blastRadius` x `radiusFactor`), hurting what is inside by
/// (damage + random x variance) x (1 - distance / ring radius) a second.
pub const Blast = struct {
    radius: f32 = 0,
    rate: f32 = 60,
    damage: f32 = 0,
    variance: f32 = 0,
    threshold: f32 = 1e9,
    shield_crew_modifier: f32 = 0,
    hull_crew_modifier: f32 = 0,
    /// The ring's look (ShockwaveExplosion::ConstructGeometry and
    /// AdjustLighting): `texture`, `color` (0-1), `rays` segments and
    /// `fadeFactor` (the share of the end radius drawn at full colour).
    texture: []const u8 = "",
    color: [3]f32 = .{ 1, 1, 1 },
    rays: u16 = 16,
    fade_factor: f32 = 0.5,
};

pub const Ordnance = struct {
    odf: []const u8 = "",
    class_label: []const u8 = "",
    damage: f32 = 0,
    /// `damageBase` is a lookup too (Ordnance::PrecomputeDamage): the
    /// value for particular target classes.
    damage_by_target: []const TargetChance = &.{},
    damage_variance: f32 = 0,
    /// Units per second; very fast ordnance (phasers) hits instantly.
    speed: f32 = 1e6,
    /// Seconds the shot (or beam effect) lasts.
    life_span: f32 = 1,
    special_energy_cost: f32 = 0,
    /// Visuals: sprite (`Sprite`) and its half-width (`Radius`).
    sprite: []const u8 = "",
    sprite_radius: f32 = 4,
    /// `spriteDuration`: seconds to play the sprite's flipbook once (0:
    /// the sprite's own animation length).
    sprite_duration: f32 = 0,
    /// `Length`: pulse phasers' streak length (PulsePhaser::Submit).
    length: f32 = 0,
    /// Phasers: the flare at the muzzle (`flareSprite`, PhaserClass
    /// +0x160), `flareRadiusMultiplier` (+0x180) x `Radius` across, and
    /// `travelTimeFraction` (BeamClass +0x15c), which sets how long it
    /// lasts (Phaser::Init 0x57ecb0).
    flare_sprite: []const u8 = "",
    flare_radius_multiplier: f32 = 1,
    /// The shot's colour as a game palette index (`shotColor`), if any.
    shot_colour: ?u8 = null,
    travel_time_fraction: f32 = 0,
    /// The light a shot casts on what is near it (OrdnanceClass:
    /// `lightColor`, three fractions; null without one),
    /// `lightFalloffStart` (exe default 100) and `lightFalloffRange`
    /// (exe default 5).
    light_colour: ?[3]f32 = null,
    light_falloff_start: f32 = 100,
    light_falloff_range: f32 = 5,
    /// Damage above this, absorbed by shields, still costs crew.
    damage_threshold: f32 = 1e9,
    /// Percent of the crew lost per point of damage above the threshold
    /// (shields up) / per point of hull damage.
    shield_crew_modifier: f32 = 0,
    hull_crew_modifier: f32 = 0,
    /// Passes through shields (`ignoreShield`).
    ignore_shield: bool = false,
    /// Visuals of a hit on shields: the model drawn around the target
    /// (`shieldGeometryName`; the game's default `xshldx01`) and seconds
    /// it shows (`shieldDuration`, default 0.8).
    shield_geometry: []const u8 = "",
    shield_duration: f32 = 0.8,
    /// Artillery (`classLabel = "artillery"`, ArtilleryClass): the shell
    /// flies to where the target was and its `objectName` explosion does
    /// the damage there.
    blast: ?Blast = null,

    pub fn instant(self: Ordnance) bool {
        return self.speed >= 10_000;
    }
};

/// What freighters carry and docks take.
pub const Cargo = enum(u8) { dilithium, latinum, metal, biomatter };
const cargo_names = [_][]const u8{ "Dilithium", "Latinum", "Metal", "Biomatter" };
const cargo_lower = [_][]const u8{ "dilithium", "latinum", "metal", "biomatter" };

pub const Resource = struct {
    /// Amounts by `Cargo`: moons (`amtDilithium`), latinum nebulae
    /// (`amtLatinum`), planets (`amtMetal`, `amtBiomatter`).
    amounts: [4]f32 = @splat(0),
    /// Units per second one miner takes (`miningRate`).
    mining_rate: f32,
    infinite: bool,
    /// Once no more than `trickle_amount` is left (`trickleAmount`), the
    /// amount stays there and mining goes on at this fraction of the rate
    /// (`trickleMiningRateFraction`; ResourceInterface::MineResource).
    trickle_fraction: f32 = 0,
    trickle_amount: f32 = 0,
};

pub const Miner = struct {
    /// Capacity by `Cargo` (`maxDilithium`, `maxLatinum`, `maxMetal`,
    /// `maxBiomatter`).
    capacity: [4]f32 = @splat(0),
    /// Distance from the moon's centre within which it mines (the mining
    /// beam ordnance's `targetRange`).
    reach: f32 = 400,
};

pub const Nebula = struct {
    /// `nebulaType`: 1 radioactive, 2 metreon, 3 mutara, 4 metaphasic,
    /// 5 cerulean/tachyon, 6 fluidic.
    nebula_type: i32 = 0,
    disable_weapons: bool = false,
    disable_shields: bool = false,
    disable_sensors: bool = false,
    disable_crew: bool = false,
    disable_cloak: bool = false,
    /// `damageValue`: damage per second.
    damage: f32 = 0,
    /// `regenValue`: shield points regained per second.
    regen: f32 = 0,
    /// `repairValue`: points every subsystem is repaired per second.
    repair: f32 = 0,
    hide_contents: bool = false,
    /// Its point light ("Nebula Glow", NebulaClass +0x22c..): the colour
    /// (`red_glow`, `green_glow`, `blue_glow`, 0.5 each by default), how
    /// far it pulses (`*_glow_range`, 0) and how fast
    /// (`speed_change_period_divisor`, about 0.319; Simulate_Nebula_Lights
    /// takes sin of it times the time).
    glow: [3]f32 = .{ 0.5, 0.5, 0.5 },
    glow_range: [3]f32 = .{ 0, 0, 0 },
    glow_rate: f32 = 0.319,
    /// Speed effects (NebulaClass +0x24c..+0x254): `craft_max_speed_fraction`
    /// (> 0: craft are limited to that fraction of their impulse speed),
    /// else `craft_speed_limit` (>= 0: an absolute limit) and
    /// `craft_speed_coefficient` (default 0.5).
    speed_coefficient: f32 = 0.5,
    max_speed_fraction: f32 = 0,
    speed_limit: f32 = -1,
    /// Path planning (NebulaClass +0x258, +0x25c): the cost per cell of
    /// its footprint in the impulse cost map (`pathing_cost`, default
    /// DEFAULT_TERRAIN_VALUE) and whether it is stamped at all
    /// (`addToPathPlanner`, default 1).
    pathing_cost: f32 = 100,
    add_to_path_planner: bool = true,
};

/// Specials that are always on: no button on the action bar, no hotkey,
/// never fired (only cloak detection).
pub fn isPassive(kind: SpecialKind) bool {
    return kind == .detect_cloak;
}

pub fn isStation(kind: Kind) bool {
    return switch (kind) {
        .starbase, .shipyard, .mining, .research, .sensor, .trading_station, .station => true,
        else => false,
    };
}

/// What a special weapon does (by its weapon or ordnance `classLabel`).
pub const SpecialKind = enum {
    /// Ordnance with `damageBase`: fired like a weapon.
    damage,
    /// `tractor_bm`, `holding_bm`: the target cannot move.
    hold,
    /// `shield_disruptor`: the target's shields drop and stay down.
    shield_disruptor,
    /// `selfdestruct`: after `timer` s, destroys itself and damages
    /// everything within `radius`.
    self_destruct,
    /// `regeneration`: repairs `regenModifier`% of the hull at once.
    regeneration,
    /// `speed_boost`: `speedModifier` x speed for a while.
    speed_boost,
    /// `cloakingdevice`: toggles cloak; cloaked ships cannot fire and are
    /// not targeted by teams that do not detect them.
    cloak,
    /// `detectcloak`: always on (the ODFs: "Always on, has no button and
    /// no hotkey"): cloaked enemies within the carrier's sensor range
    /// (the ODFs give no radius of their own: its `rangeScan`, with the
    /// team's sensor upgrade) are seen by the carrier's team.
    detect_cloak,
    /// `ionstorm_tp`: a torpedo that leaves an ion storm (`objectName`,
    /// class `ionstorm_obj`) where it lands: everything inside its
    /// `effectRadius` (value) takes `damageValue` (rate) a second for its
    /// `lifeTimer` (duration).
    ion_storm,
    /// Colonising (the colony ship's pod launcher, ordnance class
    /// `ColonizerPod`, or the Borg beam, `colonybm`): used on a planet it
    /// starts the colonise order (AiCommand 38). `value` is the colonists
    /// one pod carries (`partySize`; the beam's `transferAmount`).
    colonize,
    /// Black hole generator (toggle weapon firing `blackholecreator`
    /// ordnance): the ship explodes and leaves a black hole that grows
    /// and shrinks again, damaging every craft inside (BlackHoleCreator).
    black_hole,
    /// Temporal displacement (ordnance `temporal`): every enemy craft
    /// within `value` (the ordnance's `Radius`) of the aimed point is
    /// frozen for `duration` (its `lifeSpan`): TimedPause.
    temporal,
    /// An ordnance whose hit puts a timed effect on the craft (or does a
    /// one-off thing to it): see `EffectSpec`. Delivered at a target, or
    /// with `area` at every matching craft in range (AreaEffectCannon /
    /// AreaEffectMissile).
    effect,
    /// Not implemented yet.
    unsupported,
};

/// BlackHoleCreatorClass (0x573610): the ordnance's `radius` x a scale
/// from `initialScale` up to `maxScale` over `expansionTime`, then back
/// over `retractionTime`. `timeAtMaxSize` is read under the key
/// "timeAtMaxSize " (with a space), which no ODF matches, so it is 0.
/// The model (`shotGeometry`) is drawn at `visualFactor` x the scale.
/// With `centerEffectOnTarget` it forms on the target (not a planet),
/// else on the ship.
/// What an effect ordnance's hit does (its Hit or Simulate): the
/// SpecialObjectEffect it attaches, or a one-off change.
pub const SpecialEffect = enum {
    none,
    /// TimedDisable of `system` (SYSTEM_TYPE 1 weapons, 2 engines, 3
    /// shields and drop them, 4 shields, 5 life support, 6 sensors) for
    /// `duration`. With `force` the craft is also pushed away (repulsion).
    disable,
    /// PoleronTorpedo: one of shields, engines, weapons, life support or
    /// sensors at random.
    disable_random,
    /// TimedDrain of `system` (7 crew, 8 shields) at `rate` a second for
    /// `duration`.
    drain,
    /// VampireEffect: `system` (7 crew, 8 shields) at `rate` a second from
    /// the target to the owner, for `duration`.
    vampire,
    /// ConvertEffect: the target's special energy at `rate` a second into
    /// the owner's shields, for `duration`.
    convert,
    /// TimedInvincible for `duration`.
    invincible,
    /// TimedHyper for `duration` with `mods` (fire, repair, turn, damage,
    /// speed, hit).
    hyper,
    /// TimedChangeTeam: the target joins the owner's team for `duration`.
    take_over,
    /// TimedGoRabid: the target attacks whatever is nearest, friend or
    /// foe, for `duration`.
    rabid,
    /// LineOfSightEffect: the owner's team sees what the target sees for
    /// `duration`.
    share_sight,
    /// TimedCrewDisruption: the crew cannot work the ship's weapons for
    /// `duration`.
    crew_disrupt,
    /// FedRepairTeam: every system repaired and `amount` x full shields
    /// back.
    repair,
    /// FedShieldEmitter: `amount` shields to an ally.
    add_shields,
    /// BorgEnergyEmitter: `amount` special energy to an ally.
    add_energy,
    /// PsychonicBlast: `amount` of the crew killed.
    kill_crew,
    /// KlingonCommandoTeam: a boarding party of `amount` Klingons.
    board,
    /// AccelCannon on a planet: up to `amount` civilians and `rate` crew
    /// killed.
    planet_kill,
    /// TimedDamageEffect (drones): `rate` damage a second for `duration`.
    dot,
    /// TimedScrambleInterface (nanites): opensa2 has no interface to
    /// scramble, so the crew is disrupted for `duration`.
    scramble,
    /// TimedHoloEffect: the target shows as `name`'s class (holo emitter:
    /// the owner's; hologram generator on the ship itself: the target's)
    /// to other teams for `duration`.
    disguise,
    /// ManheimEffect::CloneShip: a copy of the target joins the owner's
    /// team for `duration`.
    clone,
    /// Transwarp conduit, transient rift: the ship goes to the aimed
    /// point.
    teleport,
    /// WormholeGenerator (mass transwarp): the ship and its allies within
    /// `radius` go to the aimed point, keeping their places.
    mass_teleport,
    /// QuantumEffect::OpenWormholes: a ship of class `name` comes out of
    /// a wormhole beside the owner, on its team.
    summon,
    /// SeparatingWeapon: the ship splits into `name` and `name2`.
    separate,
    /// FusingWeapon: the ship and an ally of its class within `radius`
    /// fuse into `name`, for `amount` metal.
    fuse,
    /// A toggle (ReflectWeapon, RangedObjectAffector, point defense,
    /// phase cloak, flux wave): using it switches it on or off; see
    /// `Toggle`.
    toggle,
    /// UtritiumBeam / NebulaCreator: a nebula object `name` at the point
    /// for `duration` (an Utritium ball damages `rate` a second within
    /// `radius`).
    make_nebula,
    /// NebulaFlux::Hit: `amount` damage to every craft in a nebula within
    /// `radius` of the point.
    nebula_flux,
    /// MineLayer: a mine at the ship that slows (`amount`) the first enemy
    /// within `radius`.
    mine,
    /// Tech assimilation: the owner takes the target's special energy and
    /// its first special weapon is copied (not done: see the docs).
    tech_assim,
};

/// What a toggle does while on.
pub const Toggle = enum { none, reflect, sensor_scramble, weapon_enhance, cloak_enhance, point_defense, flux_wave };

pub const EffectSpec = struct {
    effect: SpecialEffect = .none,
    system: u8 = 0,
    duration: f32 = 0,
    rate: f32 = 0,
    amount: f32 = 0,
    force: f32 = 0,
    mods: [6]f32 = .{ 1, 1, 1, 1, 1, 1 },
    radius: f32 = 0,
    name: []const u8 = "",
    name2: []const u8 = "",
    /// The effect's look on the craft it is on (`particleArt`: a SOD
    /// with particle emitters, an ST3D_Instance on the craft while the
    /// effect lasts).
    art: []const u8 = "",
    toggle: Toggle = .none,
    /// Toggles: seconds between pulses, and two values (reflection ratio
    /// and the share hit back; percent reduction; damage and range
    /// factors).
    period: f32 = 0,
    a: f32 = 0,
    b: f32 = 0,
};

/// AreaEffectCannon / AreaEffectMissile (0x660150): fired at every craft
/// within `range` (hull to hull) of the ship matching `condition` (1: not
/// enemies, 2: not allies, 0: any), at most `max_targets` (0: no limit).
pub const AreaSpec = struct {
    condition: i32 = 0,
    max_targets: i32 = 0,
    range: f32 = 0,
};

pub const BlackHoleSpec = struct {
    radius: f32 = 0,
    initial_scale: f32 = 0,
    max_scale: f32 = 1,
    expansion_time: f32 = 1,
    retraction_time: f32 = 1,
    time_at_max: f32 = 0,
    visual_factor: f32 = 1,
    center_on_target: bool = false,
    model: []const u8 = "",
};

pub const Special = struct {
    odf: []const u8,
    name: []const u8 = "",
    /// The effect's class label (ordnance's, else the weapon's).
    effect_class: []const u8 = "",
    kind: SpecialKind = .unsupported,
    /// Special energy per use.
    cost: f32 = 0,
    range: f32 = 0,
    /// Seconds before it can be used again (`shotDelay`, at least 1).
    cooldown: f32 = 1,
    need_target: bool = false,
    /// `ignoreValidAsTarget`: used on its own even at a ship the team is
    /// boarding (holding beams, commandos, tech assimilation).
    ignore_boarding: bool = false,
    /// Aimed at a point in space (`targetLocation`); a target object
    /// stands for its position.
    target_location: bool = false,
    /// Kind-specific: damage a second (ion storm).
    rate: f32 = 0,
    /// The object an ordnance leaves behind (`objectName`), for visuals.
    leaves: []const u8 = "",
    /// Projectile speed (`shotSpeed`) for effects that travel first.
    speed: f32 = 0,
    /// Kind-specific: radius (self destruct), percent (regeneration),
    /// multiplier (speed boost).
    value: f32 = 0,
    /// Seconds the effect lasts (`lifeSpan` / `timer`).
    duration: f32 = 0,
    black_hole: BlackHoleSpec = .{},
    /// The wave shown when an area weapon or affector fires
    /// (AreaEffectCannon `waveName`, RangedObjectAffector `wave_Effect`:
    /// a ShockwaveExplosion as wide as the weapon's range), no damage.
    wave: ?Blast = null,
    /// Cloaks: special energy a second while cloaked (PhaseCloakDevice
    /// `energyDrainRate`).
    drain: f32 = 0,
    fx: EffectSpec = .{},
    area: ?AreaSpec = null,
    /// Colony pods (ColonizerPod ordnance): how far off the planet's
    /// surface the colony ship works (`orbitRange`), the pod's model
    /// (`shotGeometry`, without ".sod"), and its trail: a palette index
    /// (`shotColor`) and how long a trail puff lasts (`spriteDuration`).
    pod_orbit: f32 = 0,
    model: []const u8 = "",
    trail_colour: u8 = 0,
    trail_time: f32 = 0,
    /// The weapon's hardpoints (`weaponHardpoints<n>`), for visuals.
    hardpoints: []const []const u8 = &.{},
    /// Beam ordnance drawn by the sim's own records (the Borg colonising
    /// beam): `Sprite`, `Radius`, `spriteDuration`.
    sprite: []const u8 = "",
    sprite_radius: f32 = 0,
    sprite_duration: f32 = 0,
    /// For `.damage`: the weapon as an ordinary one.
    weapon: Weapon = .{ .odf = "" },
};

/// Seconds a speed boost lasts (not in the ODFs; assumption).
pub const speed_boost_seconds: f32 = 10;

pub const ObjectType = struct {
    /// ODF name without its extension (e.g. "fdestroy").
    odf: []const u8,
    kind: Kind,
    class_label: []const u8 = "",
    /// Display name, e.g. "Defiant Class".
    unit_name: []const u8 = "",
    race: []const u8 = "",
    /// `shipclass`, e.g. "destroyer".
    ship_class: []const u8 = "",
    /// Names the game gives units of this type (`possibleCraftNames`).
    craft_names: []const []const u8 = &.{},
    /// `shipType` letter (0 if none): A-D and F are capital ships to the
    /// mission scripts (`CountCapitalShips`).
    ship_type: u8 = 0,
    build_time: f32 = 0,
    /// Construction sparks (BuildingEffect): the sprite that runs along
    /// each newly built edge (`weldingSpriteName`, default xspark), how
    /// fast it runs (`weldingSpeed`, edges per second), its animation
    /// speed (`weldingAnimSpeed`) and scale (`weldingRadius`). Defaults
    /// from GameObjectClass::GameObjectClass 0x4cc220.
    welding: Welding = .{},
    /// Construction ships (ConstructionRigClass, classLabel
    /// "constructionrig"): the worker bees they send to weld.
    bees: ?WorkerBees = null,
    /// Species 8472's embryos (classLabel "evolver", EvolverClass): they
    /// build in place and turn into what they build (Evolver::FinishBuild
    /// 0x4b0fd0).
    evolver: bool = false,
    /// A ship that builds like a shipyard (`builder_ship = 1`, the 8472
    /// mothership).
    builder_ship: bool = false,
    /// The kind its `classLabel` alone gives, which decides the object the
    /// original builds even when `ship = 1` makes `kind` a ship. The
    /// Starbase constructor (0x4bd870) sets Entity flag 0x400 and the
    /// MiningStation one (0x4b4360) 0x200000, so the 8472 mothership
    /// (classLabel "starbase") and transmuter ("mining") carry them.
    class_kind: Kind = .other,
    costs: Costs = .{},
    /// `maxHealth`. The ODF comments call it shield strength; whether it is
    /// shields or hull in the original is still to be verified.
    max_health: f32 = 0,
    /// `attackPower` and `intrinsicValue` (CraftClass +0x208/+0x204): what
    /// the computer players' strategic maps weigh a craft by.
    attack_power: f32 = 0,
    intrinsic_value: f32 = 0,
    /// Research pods (classLabel "pod", ResearchPodClass): what a research
    /// station researches. A station holds one of each kind
    /// (ResearchStation::IsItemBuildable 0x4ba4a0).
    research_pod: bool = false,
    /// Research pods that upgrade ships (`isShipUpgrade`,
    /// ResearchPodClass +0x450): announced as ShipUpgrade*, not Research*.
    ship_upgrade: bool = false,
    /// Ship upgrade pods (ResearchPodClass +0x454..+0x45c): the level
    /// (`upgradeLevel`), the system they improve (`upgradeSystem`, one of
    /// craftSystemName: SHIELD_GENERATOR, ENGINES, WEAPON_CONTROL,
    /// LIFE_SUPPORT, SENSORS = 0..4; null if none) and by how much
    /// (`upgradeMultiplier`).
    upgrade_level: u8 = 0,
    upgrade_system: ?u8 = null,
    upgrade_multiplier: f32 = 1,
    /// Research stations: where their pods sit (`podHardpoints`,
    /// ResearchStationClass +0x490), in order.
    pod_hardpoints: []const []const u8 = &.{},
    /// Producers: where what they build appears (`buildHardpoint`,
    /// ProducerClass; default hp01).
    build_hardpoint: []const u8 = "hp01",
    /// Repair facilities: where ships dock (`repairHardpoint`,
    /// ShipyardClass +0x490; default "repair", the ShipyardClass default).
    repair_hardpoint: []const u8 = "repair",
    /// `repairSide` (ShipyardClass +0x4a0): ships waiting in the repair
    /// line move sideways by their half width, 1 to the right of the
    /// line's way in, 2 to the left; 0 not at all.
    repair_side: u8 = 0,
    /// Stations freighters unload at: where they dock (`dockingHardpoint`;
    /// MiningStationClass +0x4a0, default "dock"; StarbaseClass +0x4c8,
    /// default its build hardpoint). Null: that default.
    docking_hardpoint: ?[]const u8 = null,
    /// How its model animates from the start (`animation`, GameObjectClass
    /// +0x98; GameObject::InitializeGeometry): 1 once, 2 looping, else off
    /// (first frame) until an event plays it.
    animation: u8 = 0,
    /// Shipyards: the model's animation follows building
    /// (`buildAnimation`, ShipyardClass +0x49c) and docking for repair
    /// (`repairAnimation`, +0x49d).
    build_animation: bool = false,
    repair_animation: bool = false,
    shield_rate: f32 = 0,
    max_special_energy: f32 = 0,
    special_energy_rate: f32 = 0,
    subsystems: [5]f32 = @splat(0),
    /// Seconds per hit point a damaged subsystem repairs.
    repair_times: [5]f32 = @splat(1),
    /// Percent chances per `HitTarget`; default: everything to the hull.
    hit_percent: [7]f32 = .{ 100, 0, 0, 0, 0, 0, 0 },
    /// `<system>CrewLoss`: percent of the crew lost when a system is
    /// destroyed (Craft::mDamageSystem).
    crew_loss: [5]f32 = @splat(0),
    /// `disableShieldsOnTransport` (CraftClass +0x1f4, default on): the
    /// transporter's shields drop with every party it sends.
    disable_shields_on_transport: bool = true,
    /// `isHero` (CraftClass +0x3c4): a longer death sequence.
    hero: bool = false,
    /// `saneCrewLossMethod` (CraftClass +0x1f7).
    sane_crew_loss: bool = false,
    /// `shieldProtection` (GameObjectClass +0x400); null: RTS_CFG.h's
    /// SHIELD_DAMAGE_PROTECTION.
    shield_protection: ?f32 = null,
    /// Model hardpoints near each part (`<system>TargetHardpoints` in
    /// subsystem order, then `criticalTargetHardpoints` for the crew and
    /// `hullTargetHardpoints`).
    target_hardpoints: [7][]const []const u8 = @splat(&.{}),
    /// Model bounding radius (with `scaleSOD`); 0 without size data.
    radius: f32 = 0,
    /// Asteroid field: `fieldRadius`.
    field_radius: f32 = 0,
    /// The model's box on the ground plane in game coordinates around the
    /// object (min x, max x, min z, max z; scaled), and the ODF's placement
    /// margins (CraftClass +0x214..+0x224: `footprintBuffer` all round,
    /// `eastBuffer`, `westBuffer`, `northBuffer`, `southBuffer`).
    box: [4]f32 = .{ 0, 0, 0, 0 },
    footprint_buffer: f32 = 0,
    side_buffers: [4]f32 = .{ 0, 0, 0, 0 },
    /// Nebula: `effectRadius`.
    effect_radius: f32 = 0,
    /// Minimap: the sprite whose texture this object paints into the
    /// cached map (`mapSprite`, "none" for none; nebulae and asteroid
    /// fields) and the side of that patch in map texels (`mapSize`,
    /// default 1).
    map_sprite: []const u8 = "",
    map_size: f32 = 1,
    /// Nebula effects on ships inside `effect_radius`.
    nebula: ?Nebula = null,
    /// Black hole: `EventRadius` (solid) and `GravityRadius` (no warp).
    event_radius: f32 = 0,
    gravity_radius: f32 = 0,
    /// A black hole's pull at the edge of its GravityRadius, in units a
    /// second squared (`GravityForce`, BlackHoleClass +0x1ec, default 50).
    gravity_force: f32 = 50,
    /// Seconds after a hit before shields recharge (`shieldDelay`).
    shield_delay: f32 = 3,
    /// Percent of the crew lost per second without life support.
    life_support_loss: f32 = 0,
    /// Number of `weaponN` entries.
    weapon_count: u8 = 0,
    /// Ordinary weapons (see `Weapon`).
    weapons: []const Weapon = &.{},
    /// Special weapons, used on command (mining beams are left out: they
    /// belong to the economy).
    specials: []const Special = &.{},
    /// Mining stations: the freighter that comes with a newly built one
    /// (`freighterName`; MiningStation::BuildFreighter).
    freighter_name: []const u8 = "",
    /// The mining beam's look (a weapon whose ordnance is a `minebm`):
    /// freighters' mining beams and orbital stations' extraction beams.
    mine_beam: ?MineBeam = null,
    /// `canAttack = 0` (freighters): never fires.
    can_attack: bool = true,
    /// ODF names this object can build (`buildItemN`).
    build_items: []const []const u8 = &.{},
    /// Minable object (dilithium moon): via `has_resource` and the
    /// `resource` ODF.
    resource: ?Resource = null,
    /// Freighter (`miner = 1`).
    miner: ?Miner = null,
    /// Mining station: accepts dilithium (`resourcesCanHandle`) and unloads
    /// freighters at `dilithiumTransferRate` per second.
    /// Docks: unload rate by `Cargo` (`<cargo>TransferRate`, for the cargo
    /// in `resourcesCanHandle`; starbases list none and take latinum).
    dock_rates: [4]f32 = @splat(0),
    /// Docks that convert cargo into biomatter (Species 8472 transmuter:
    /// `<cargo>ConversionRate` biomatter per unit).
    conversion: [4]f32 = @splat(0),
    /// Orbital stations (`p_mining` handling metal): extract metal from the
    /// planet they orbit; `miningMultiplier`.
    orbital_multiplier: f32 = 0,
    /// Planet bases (`classLabel = "p_mining"`, PlanetMiningBaseClass):
    /// placed on a planet, they are built in orbit and then circle it once
    /// every `orbitTime` seconds (class default 45).
    planet_base: bool = false,
    orbit_time: f32 = 45,
    /// The crew it holds (`maximumCrew`).
    max_crew: f32 = 0,
    /// Crew per second taken from the team while recrewing (`recrewRate`;
    /// the game's CraftClass default is 10).
    recrew_rate: f32 = 10,
    /// Wormholes: seconds to open or close (`AnimationTime`).
    wormhole_time: f32 = 2,
    /// Wormholes (WormholeClass +0x208..+0x21c): within `SpeedEffectRange`
    /// of the centre a ship goes up to `MaxSpeedFactor` x faster, within
    /// `ScaleEffectRange` it is stretched up to `MaxScaleFactor` x long.
    wormhole_speed_range: f32 = 50,
    wormhole_max_speed: f32 = 4,
    wormhole_scale_range: f32 = 50,
    wormhole_max_scale: f32 = 2.5,
    /// Docked ships are repaired here (`repairFacility`, ShipyardClass
    /// +0x49a: default 1 for shipyards; StarbaseClass's constructor sets
    /// it to 0); repair ships mend others at `repairRate` times the
    /// dry-dock rates; `can_repair = 0` ships cannot be repaired.
    repair_facility: bool = false,
    /// Ships are recycled here (`decommissionFacility`, +0x49b: the same
    /// defaults).
    decommission_facility: bool = false,
    repair_rate: f32 = 0,
    can_repair: bool = true,
    /// Trading: cargo ships (`classLabel = "cargo_ship"`) and what they
    /// hold (`m_maxResource`); trading stations' load/unload rate per
    /// second (`cargoTransferRate`) and their share of trade profit
    /// (`percentTradeProfit`).
    cargo_ship: bool = false,
    /// `scout` (CraftClass +0x210): computer players keep one in
    /// `patrol_one_in_n` scouts out of their strike forces.
    scout: bool = false,
    /// `colony_ship`: colonises planets with its colonising special.
    colony_ship: bool = false,
    /// Planets: `isColonizable`; the most population is that of the
    /// `maxPopulation` level (`civ_level`).
    colonizable: bool = false,
    /// Assault ships (`assault = 1`): the capture order's source
    /// (capture.odf, TRANSPORT_ATTACK).
    assault: bool = false,
    /// Whether it may attack planets (`canAttackPlanets`, CraftClass
    /// +0x211, default 0) and whether it may attack nothing else
    /// (`canOnlyAttackPlanets`, +0x212, default 0): Craft::GetAction
    /// (0x4c6d1c) gives no attack action on a planet without the first.
    can_attack_planets: bool = false,
    can_only_attack_planets: bool = false,
    /// Shipyards that turn metal into dilithium and back (`recycler = 1`,
    /// the Borg recycler) at `recycleExchangeRate` (ShipyardClass +0x4b8).
    recycler: bool = false,
    recycle_exchange_rate: f32 = 0,
    /// Planets: how fast the population grows (`civilianPopulationModifier`,
    /// PlanetClass +0x49c, default 1).
    civ_pop_modifier: f32 = 1,
    /// Planet shields: the shields the planet gets (`hitPoints`).
    planet_shield_points: f32 = 0,
    /// Planets: the civilian population level `maxPopulation` names
    /// (PlanetClass +0x490, s_populationLevels: 0 unpopulated, 1 sparse,
    /// 2 light, 3 medium, 4 heavy).
    civ_level: u8 = 0,
    trade_capacity: f32 = 500,
    /// Trading stations: the goods they trade in (`cargoKey1`..`12`, the
    /// localized name keys; TradingStationClass ctor 0x4ab950).
    trade_goods: []const []const u8 = &.{},
    cargo_transfer_rate: f32 = 50,
    trade_profit_percent: f32 = 15,
    /// Multiplier on the race's boarding strength (`boardingPartyStrength`,
    /// assault ships 5; default 1).
    boarding_party_strength: f32 = 1,
    /// UtritiumBallClass: `damageValue` a second, `lifeTimer` seconds.
    utritium_damage: f32 = 0,
    utritium_life: f32 = 20,
    /// `percentNebulaWarn` (CraftClass +0x3e0, default 0.3): below this
    /// fraction of crew, or of both shields and hull, a harmful nebula
    /// gives the NebulaDeathImminent warning.
    percent_nebula_warn: f32 = 0.3,
    /// Sensor range (`rangeScan`; craft and stations inherit 800).
    range_scan: f32 = 0,
    /// Sensor range with the sensors knocked out (`damagedScan`).
    damaged_scan: f32 = 0,
    /// Starbases and planets: crew capacity they give their team (`maxCrewGain`).
    crew_gain: f32 = 0,
    /// Officer capacity it adds when finished (`officerGain`).
    officer_gain: f32 = 0,
    movement: Movement = .{},
    /// Voice events (events.dat names): selected, moving, attacking.
    event_select: []const u8 = "",
    event_move: []const u8 = "",
    event_attack: []const u8 = "",
    /// Repair ships, ordered to repair a ship or a station.
    event_mend_ship: []const u8 = "",
    event_mend_station: []const u8 = "",
    /// The captain's own alert voices (`eventRedAlert` ...; few ODFs have
    /// them). Without one the computer voice answers (Computer*Alert).
    event_red_alert: []const u8 = "",
    event_yellow_alert: []const u8 = "",
    event_green_alert: []const u8 = "",
    /// SOD name (`baseName`, else the ODF name) and `scaleSOD`.
    model_name: []const u8 = "",
    scale: f32 = 1,
    /// The ODF could not be resolved; everything else is default.
    missing: bool = false,
};

/// ODF name (lowercased) -> type, built on first use.
pub const Table = struct {
    arena: std.heap.ArenaAllocator,
    db: *odf.Database,
    /// Model sizes; null = all radii 0.
    sizes: ?*Sizes = null,
    map: std.StringHashMapUnmanaged(*ObjectType) = .empty,
    /// How types are read (set before the first `get`).
    options: LoadOptions = .{},

    pub fn init(gpa: Allocator, db: *odf.Database) Table {
        return .{ .arena = .init(gpa), .db = db };
    }

    pub fn deinit(self: *Table) void {
        self.arena.deinit();
    }

    pub fn get(self: *Table, odf_name: []const u8) Allocator.Error!*const ObjectType {
        const a = self.arena.allocator();
        const key = try std.ascii.allocLowerString(a, stem(odf_name));
        const gop = try self.map.getOrPut(a, key);
        if (gop.found_existing) return gop.value_ptr.*;
        const t = try a.create(ObjectType);
        t.* = try loadWith(a, self.db, odf_name, self.options);
        if (self.sizes) |sz| if (!t.missing) {
            const s = sz.size(t.model_name);
            t.radius = s.radius * t.scale;
            // Model z runs opposite to game z.
            t.box = .{ s.min[0] * t.scale, s.max[0] * t.scale, -s.max[2] * t.scale, -s.min[2] * t.scale };
        };
        gop.value_ptr.* = t;
        return t;
    }
};

fn stem(name: []const u8) []const u8 {
    return if (std.ascii.endsWithIgnoreCase(name, ".odf")) name[0 .. name.len - 4] else name;
}

/// Reads a type. Allocations (the weapon list, resolution state) go to
/// `arena`.
pub fn load(arena: Allocator, db: *odf.Database, odf_name_in: []const u8) Allocator.Error!ObjectType {
    return loadWith(arena, db, odf_name_in, .{});
}

pub const LoadOptions = struct {
    /// Instant action's Slower Physics (GameSetup::isTrekPhysics): ships
    /// move by their `trekPhysicsFile`, else by `physicsFile`
    /// (CraftClass::mLoadPhysics 0x4c0640).
    trek_physics: bool = false,
};

pub fn loadWith(arena: Allocator, db: *odf.Database, odf_name_in: []const u8, opts: LoadOptions) Allocator.Error!ObjectType {
    const gpa = arena;
    // The type outlives the caller's string (scripts pass names that live
    // in the mission DLL's memory), so it keeps its own copy. Scripts and
    // build lists may write "fente.odf": models, icons and tech are looked
    // up by the bare name.
    const odf_name = try arena.dupe(u8, stem(odf_name_in));
    var obj = db.resolve(gpa, odf_name) catch return .{ .odf = odf_name, .kind = .other, .missing = true };
    defer odf.deinitObject(&obj, gpa);
    const label = obj.getString("classLabel") orelse "";
    var t: ObjectType = .{
        .odf = odf_name,
        .kind = if (obj.getBool("ship") orelse false) .ship else Kind.fromClassLabel(label),
        .class_label = label,
        .unit_name = obj.getString("unitName") orelse "",
        .race = obj.getString("race") orelse "",
        .ship_class = obj.getString("shipclass") orelse "",
        .craft_names = craftNames(arena, &obj) catch &.{},
        .ship_type = if (obj.getString("shipType")) |st| (if (st.len > 0) std.ascii.toUpper(st[0]) else 0) else 0,
        .build_time = obj.getFloat("buildTime") orelse 0,
        .research_pod = std.ascii.eqlIgnoreCase(std.mem.trim(u8, obj.getString("classLabel") orelse "", "\" \t"), "pod"),
        .bees = if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, obj.getString("classLabel") orelse "", "\" \t"), "constructionrig")) workerBees(arena, &obj) else null,
        .evolver = std.ascii.eqlIgnoreCase(std.mem.trim(u8, label, "\" \t"), "evolver"),
        .builder_ship = obj.getBool("builder_ship") orelse false,
        .welding = .{
            .sprite = std.mem.trim(u8, obj.getString("weldingSpriteName") orelse "xspark", "\" \t"),
            .speed = obj.getFloat("weldingSpeed") orelse 1,
            .anim_speed = obj.getFloat("weldingAnimSpeed") orelse 4,
            .radius = obj.getFloat("weldingRadius") orelse 1,
        },
        .costs = .{
            .officers = obj.getFloat("officerCost") orelse 0,
            .crew = obj.getFloat("crewCost") orelse 0,
            .dilithium = obj.getFloat("dilithiumCost") orelse 0,
            .metal = obj.getFloat("metalCost") orelse 0,
            .latinum = obj.getFloat("latinumCost") orelse 0,
            .biomatter = obj.getFloat("biomatterCost") orelse 0,
        },
        .max_health = obj.getFloat("maxHealth") orelse 0,
        .attack_power = obj.getFloat("attackPower") orelse 0,
        .intrinsic_value = obj.getFloat("intrinsicValue") orelse 0,
        .shield_rate = obj.getFloat("shieldRate") orelse 0,
        .max_special_energy = obj.getFloat("maxSpecialEnergy") orelse 0,
        .special_energy_rate = obj.getFloat("specialEnergyRate") orelse 0,
    };
    for (subsystem_keys, &t.subsystems) |k, *v| v.* = obj.getFloat(k) orelse 0;
    for (repair_keys, &t.repair_times) |k, *v| v.* = @max(obj.getFloat(k) orelse 1, 0.01);
    // CraftClass defaults: hull 100, the rest 0.
    for (hit_keys, &t.hit_percent, 0..) |k, *v, i| v.* = obj.getFloat(k) orelse if (i == 0) 100 else 0;
    for (crew_loss_keys, &t.crew_loss) |k, *v| v.* = obj.getFloat(k) orelse 0;
    t.sane_crew_loss = obj.getBool("saneCrewLossMethod") orelse false;
    t.hero = obj.getBool("isHero") orelse false;
    t.animation = if (obj.getFloat("animation")) |a| @intFromFloat(@max(@min(a, 255), 0)) else 0;
    t.build_animation = obj.getBool("buildAnimation") orelse false;
    t.repair_animation = obj.getBool("repairAnimation") orelse false;
    t.disable_shields_on_transport = obj.getBool("disableShieldsOnTransport") orelse true;
    t.shield_protection = obj.getFloat("shieldProtection");
    for (target_hardpoint_keys, &t.target_hardpoints) |k, *v| {
        const hps = obj.getList(k);
        const names = try arena.alloc([]const u8, hps.len);
        for (hps, names) |tok, *nm| nm.* = std.mem.trim(u8, tok.text, "\" \t");
        v.* = names;
    }
    t.shield_delay = obj.getFloat("shieldDelay") orelse 3;
    t.model_name = if (obj.getBool("dont_load_SOD") orelse false) "" else obj.getString("baseName") orelse stem(odf_name);
    t.scale = obj.getFloat("scaleSOD") orelse 1;
    t.event_select = obj.getString("eventSelect") orelse "";
    t.event_move = obj.getString("eventMove") orelse obj.getString("eventAcknowledge") orelse "";
    t.event_attack = obj.getString("eventAttack") orelse obj.getString("eventAcknowledge") orelse "";
    t.event_mend_ship = obj.getString("eventRepairTargetShip") orelse "";
    t.event_mend_station = obj.getString("eventRepairTargetStation") orelse "";
    t.event_red_alert = obj.getString("eventRedAlert") orelse "";
    t.event_yellow_alert = obj.getString("eventYellowAlert") orelse "";
    t.event_green_alert = obj.getString("eventGreenAlert") orelse "";
    t.field_radius = obj.getFloat("fieldRadius") orelse 0;
    t.footprint_buffer = obj.getFloat("footprintBuffer") orelse 0;
    t.side_buffers = .{
        obj.getFloat("westBuffer") orelse 0,
        obj.getFloat("eastBuffer") orelse 0,
        obj.getFloat("southBuffer") orelse 0,
        obj.getFloat("northBuffer") orelse 0,
    };
    if (obj.getString("mapSprite")) |raw| {
        const ms = std.mem.trim(u8, raw, "\"");
        if (ms.len > 0 and !std.ascii.eqlIgnoreCase(ms, "none")) t.map_sprite = ms;
    }
    t.map_size = obj.getFloat("mapSize") orelse 1;
    t.effect_radius = obj.getFloat("effectRadius") orelse 0;
    if (t.kind == .nebula) t.nebula = .{
        .nebula_type = obj.getInt("nebulaType") orelse 0,
        .disable_weapons = obj.getBool("disableWeapons") orelse false,
        .disable_shields = obj.getBool("disableShields") orelse false,
        .disable_sensors = obj.getBool("disableSensors") orelse false,
        .disable_crew = obj.getBool("disableCrew") orelse false,
        .disable_cloak = obj.getBool("disableCloak") orelse false,
        .damage = obj.getFloat("damageValue") orelse 0,
        .regen = obj.getFloat("regenValue") orelse 0,
        .repair = obj.getFloat("repairValue") orelse 0,
        .hide_contents = obj.getBool("hideContents") orelse false,
        .glow = .{ obj.getFloat("red_glow") orelse 0.5, obj.getFloat("green_glow") orelse 0.5, obj.getFloat("blue_glow") orelse 0.5 },
        .glow_range = .{ obj.getFloat("red_glow_range") orelse 0, obj.getFloat("green_glow_range") orelse 0, obj.getFloat("blue_glow_range") orelse 0 },
        .glow_rate = obj.getFloat("speed_change_period_divisor") orelse 0.319,
        .speed_coefficient = obj.getFloat("craft_speed_coefficient") orelse 0.5,
        .max_speed_fraction = obj.getFloat("craft_max_speed_fraction") orelse 0,
        .speed_limit = obj.getFloat("craft_speed_limit") orelse -1,
        .pathing_cost = obj.getFloat("pathing_cost") orelse 100,
        .add_to_path_planner = (obj.getInt("addToPathPlanner") orelse 1) != 0,
    };
    t.event_radius = obj.getFloat("EventRadius") orelse 0;
    t.gravity_radius = obj.getFloat("GravityRadius") orelse 0;
    t.gravity_force = obj.getFloat("GravityForce") orelse t.gravity_force;
    t.life_support_loss = obj.getFloat("lifeSupportLoss") orelse 0;
    // Buildings get a "station" kind when their class label is unknown.
    if (t.kind == .other and (obj.getBool("building") orelse false)) t.kind = .station;
    t.cargo_ship = std.ascii.eqlIgnoreCase(label, "cargo_ship") or (obj.getBool("cargo_ship") orelse false);
    t.class_kind = Kind.fromClassLabel(label);
    t.scout = obj.getBool("scout") orelse false;
    t.trade_capacity = obj.getFloat("m_maxResource") orelse t.trade_capacity;
    {
        var goods: std.ArrayList([]const u8) = .empty;
        var kb: [16]u8 = undefined;
        for (1..13) |k| {
            const key = std.fmt.bufPrint(&kb, "cargoKey{d}", .{k}) catch break;
            const v = obj.getString(key) orelse continue;
            const name = std.mem.trim(u8, v, "\" \t");
            if (name.len > 0) goods.append(arena, name) catch break;
        }
        t.trade_goods = goods.items;
    }
    t.colony_ship = obj.getBool("colony_ship") orelse false;
    t.colonizable = obj.getBool("isColonizable") orelse false;
    t.assault = obj.getBool("assault") orelse false;
    t.can_attack_planets = obj.getBool("canAttackPlanets") orelse false;
    t.can_only_attack_planets = obj.getBool("canOnlyAttackPlanets") orelse false;
    t.recycler = obj.getBool("recycler") orelse false;
    t.ship_upgrade = obj.getBool("isShipUpgrade") orelse false;
    if (obj.getFloat("upgradeLevel")) |lv| t.upgrade_level = @intFromFloat(std.math.clamp(lv, 0, 255));
    t.upgrade_multiplier = obj.getFloat("upgradeMultiplier") orelse 1;
    if (obj.getString("upgradeSystem")) |sys| {
        const names = [_][]const u8{ "SHIELD_GENERATOR", "ENGINES", "WEAPON_CONTROL", "LIFE_SUPPORT", "SENSORS" };
        const name = std.mem.trim(u8, sys, "\" \t");
        for (names, 0..) |n, i| if (std.ascii.eqlIgnoreCase(n, name)) {
            t.upgrade_system = @intCast(i);
        };
    }
    t.recycle_exchange_rate = obj.getFloat("recycleExchangeRate") orelse 0;
    t.civ_pop_modifier = obj.getFloat("civilianPopulationModifier") orelse 1;
    if (obj.getString("freighterName")) |fname| {
        const trimmed = std.mem.trim(u8, fname, "\" \t");
        if (trimmed.len > 0 and !std.ascii.eqlIgnoreCase(trimmed, "Unknown")) t.freighter_name = try arena.dupe(u8, trimmed);
    }
    if (t.kind == .planet_shield) t.planet_shield_points = obj.getFloat("hitPoints") orelse 0;
    if (obj.getString("buildHardpoint")) |bh| t.build_hardpoint = try arena.dupe(u8, std.mem.trim(u8, bh, "\" \t"));
    if (obj.getString("repairHardpoint")) |rh| t.repair_hardpoint = try arena.dupe(u8, std.mem.trim(u8, rh, "\" \t"));
    if (obj.getFloat("repairSide")) |rs| t.repair_side = @intFromFloat(std.math.clamp(rs, 0, 3));
    if (obj.getString("dockingHardpoint")) |dh| t.docking_hardpoint = try arena.dupe(u8, std.mem.trim(u8, dh, "\" \t"));
    {
        const toks = obj.getList("podHardpoints");
        if (toks.len > 0) {
            const names = try arena.alloc([]const u8, toks.len);
            for (toks, names) |tk, *n| n.* = try arena.dupe(u8, std.mem.trim(u8, tk.text, "\" \t"));
            t.pod_hardpoints = names;
        }
    }
    if (obj.getString("maxPopulation")) |lv| {
        const levels = [_][]const u8{ "unpopulated", "sparse", "light", "medium", "heavy" };
        for (levels, 0..) |name, i| if (std.ascii.eqlIgnoreCase(lv, name)) {
            t.civ_level = @intCast(i);
        };
    }
    t.cargo_transfer_rate = obj.getFloat("cargoTransferRate") orelse t.cargo_transfer_rate;
    t.trade_profit_percent = obj.getFloat("percentTradeProfit") orelse t.trade_profit_percent;
    var n: u8 = 0;
    var weapons: std.ArrayList(Weapon) = .empty;
    var specials: std.ArrayList(Special) = .empty;
    var key_buf: [32]u8 = undefined;
    for (1..32) |i| {
        const key = std.fmt.bufPrint(&key_buf, "weapon{d}", .{i}) catch break;
        const name = obj.getString(key) orelse continue;
        n += 1;
        if (t.mine_beam == null) if (loadMineBeam(gpa, db, name)) |mb| {
            var b = mb;
            const hk = std.fmt.bufPrint(&key_buf, "weaponHardpoints{d}", .{i}) catch unreachable;
            const hps = obj.getList(hk);
            if (hps.len > 0) b.hardpoint = try arena.dupe(u8, hps[0].text);
            t.mine_beam = b;
        };
        if (try loadSpecial(gpa, db, name)) |sp_const| {
            var sp = sp_const;
            const hk = std.fmt.bufPrint(&key_buf, "weaponHardpoints{d}", .{i}) catch unreachable;
            const hps = obj.getList(hk);
            const hp_names = try arena.alloc([]const u8, hps.len);
            for (hps, hp_names) |tok, *nm| nm.* = try arena.dupe(u8, tok.text);
            sp.hardpoints = hp_names;
            try specials.append(arena, sp);
            continue;
        }
        var w = loadWeapon(gpa, arena, db, name) orelse continue;
        const hp_key = std.fmt.bufPrint(&key_buf, "weaponHardpoints{d}", .{i}) catch unreachable;
        const hps = obj.getList(hp_key);
        w.hardpoints = @intCast(std.math.clamp(hps.len, 1, 16));
        const names = try arena.alloc([]const u8, hps.len);
        for (hps, names) |tok, *nm| nm.* = tok.text;
        w.hardpoint_names = names;
        try weapons.append(arena, w);
    }
    t.weapon_count = n;
    t.specials = specials.items;
    t.can_attack = obj.getBool("canAttack") orelse true;
    t.weapons = if (t.can_attack) weapons.items else &.{};

    var items: std.ArrayList([]const u8) = .empty;
    for (0..64) |i| {
        const key = std.fmt.bufPrint(&key_buf, "buildItem{d}", .{i}) catch break;
        if (obj.getString(key)) |item| try items.append(arena, item);
    }
    t.build_items = items.items;

    // Moons say `has_resource = 1`; latinum nebulae only name a resource.
    const label_latinum = std.ascii.eqlIgnoreCase(label, "latinum");
    if ((obj.getBool("has_resource") orelse false) or label_latinum or t.kind == .planet) {
        if (obj.getString("resource")) |res_name| {
            if (db.resolve(gpa, res_name)) |res_const| {
                var res = res_const;
                defer odf.deinitObject(&res, gpa);
                t.resource = .{
                    .mining_rate = res.getFloat("miningRate") orelse 10,
                    .infinite = (obj.getBool("infinite") orelse false) or (res.getBool("isInfinite") orelse false),
                    .trickle_fraction = res.getFloat("trickleMiningRateFraction") orelse 0,
                    .trickle_amount = res.getFloat("trickleAmount") orelse 0,
                };
                for (cargo_names, &t.resource.?.amounts) |cn, *v| {
                    const key = std.fmt.bufPrint(&key_buf, "amt{s}", .{cn}) catch unreachable;
                    v.* = res.getFloat(key) orelse 0;
                }
            } else |_| {}
        }
    }
    if (obj.getBool("miner") orelse false) {
        t.miner = .{};
        for (cargo_names, &t.miner.?.capacity) |cn, *v| {
            const key = std.fmt.bufPrint(&key_buf, "max{s}", .{cn}) catch unreachable;
            v.* = obj.getFloat(key) orelse 0;
        }
    }
    if (t.miner == null) {
        const handles = obj.getList("resourcesCanHandle");
        for (cargo_lower, 0..) |cn, k| {
            var listed = handles.len == 0;
            for (handles) |tok| listed = listed or std.ascii.eqlIgnoreCase(tok.text, cn);
            if (!listed) continue;
            const rate_key = std.fmt.bufPrint(&key_buf, "{s}TransferRate", .{cn}) catch unreachable;
            t.dock_rates[k] = obj.getFloat(rate_key) orelse (if (handles.len > 0) 10 else 0);
            const conv_key = std.fmt.bufPrint(&key_buf, "{s}ConversionRate", .{cn}) catch unreachable;
            t.conversion[k] = obj.getFloat(conv_key) orelse 0;
        }
        if (std.ascii.eqlIgnoreCase(label, "p_mining")) {
            t.planet_base = true;
            t.orbit_time = obj.getFloat("orbitTime") orelse 45;
        }
        // Orbital processing facilities: metal from the planet below.
        if (std.ascii.eqlIgnoreCase(label, "p_mining") and handles.len > 0 and t.dock_rates[@backingInt(Cargo.metal)] > 0) {
            t.orbital_multiplier = obj.getFloat("miningMultiplier") orelse 1;
            t.dock_rates = @splat(0);
        }
    }
    t.max_crew = obj.getFloat("maximumCrew") orelse 0;
    t.recrew_rate = obj.getFloat("recrewRate") orelse t.recrew_rate;
    t.boarding_party_strength = obj.getFloat("boardingPartyStrength") orelse t.boarding_party_strength;
    t.utritium_damage = obj.getFloat("damageValue") orelse 0;
    t.utritium_life = obj.getFloat("lifeTimer") orelse 20;
    t.percent_nebula_warn = obj.getFloat("percentNebulaWarn") orelse t.percent_nebula_warn;
    t.wormhole_time = obj.getFloat("AnimationTime") orelse t.wormhole_time;
    t.wormhole_speed_range = obj.getFloat("SpeedEffectRange") orelse t.wormhole_speed_range;
    t.wormhole_max_speed = obj.getFloat("MaxSpeedFactor") orelse t.wormhole_max_speed;
    t.wormhole_scale_range = obj.getFloat("ScaleEffectRange") orelse t.wormhole_scale_range;
    t.wormhole_max_scale = obj.getFloat("MaxScaleFactor") orelse t.wormhole_max_scale;
    t.repair_facility = obj.getBool("repairFacility") orelse (t.kind == .shipyard);
    t.decommission_facility = obj.getBool("decommissionFacility") orelse (t.kind == .shipyard);
    t.repair_rate = obj.getFloat("repairRate") orelse 0;
    t.can_repair = obj.getBool("can_repair") orelse true;
    t.range_scan = obj.getFloat("rangeScan") orelse 0;
    t.damaged_scan = obj.getFloat("damagedScan") orelse 0;
    // StarbaseClass reads maxCrewGain into +0x4c0 (default 3000),
    // PlanetClass into +0x4a0 (default 10000): crew capacity the object
    // gives its team while it holds it (SetTeam/ClearTeam call
    // Team::AddCrewCapacity).
    t.crew_gain = obj.getFloat("maxCrewGain") orelse switch (t.class_kind) {
        .starbase => 3000,
        .planet => 10000,
        else => 0,
    };
    t.officer_gain = obj.getFloat("officerGain") orelse 0;
    const phys_file = if (opts.trek_physics) obj.getString("trekPhysicsFile") orelse obj.getString("physicsFile") else obj.getString("physicsFile");
    if (phys_file) |phys_name| {
        if (db.resolve(gpa, phys_name)) |phys_const| {
            var phys = phys_const;
            defer odf.deinitObject(&phys, gpa);
            t.movement = .{
                .max_speed = phys.getFloat("impulseSpeed") orelse phys.getFloat("combatSpeed") orelse 0,
                .warp_speed = phys.getFloat("warpSpeed") orelse 0,
                .combat_speed = phys.getFloat("combatSpeed") orelse 0,
                .accel = phys.getFloat("forwardAccel") orelse 1,
                .turn_rate = phys.getFloat("turnOmega") orelse 1,
                .pitch_omega = phys.getFloat("pitchOmega") orelse 0,
                .pitch_rest = phys.getFloat("pitchOmegaFractionAtRest") orelse 1,
                .pitch_default = phys.getFloat("pitchDefault") orelse 0,
            };
        } else |_| {}
    }
    return t;
}

/// A special weapon (`special = 1`), or null for ordinary weapons and
/// the economy's mining beams and colonisation pods.
/// The effect of an effect ordnance, by its class label, from its keys
/// (`specialValue` is OrdnanceClass +0x14c, the usual duration).
fn effectSpec(ord: *const odf.Object, class: []const u8) EffectSpec {
    const eq = std.ascii.eqlIgnoreCase;
    const value = ord.getFloat("specialValue") orelse 0;
    const life = ord.getFloat("lifeSpan") orelse ord.getFloat("lifespan") orelse 0;
    var f: EffectSpec = .{ .duration = value, .art = ord.getString("particleArt") orelse "" };
    if (eq(class, "warpcoreoverload")) {
        f.effect = .disable;
        f.system = 2;
    } else if (eq(class, "posijammer")) {
        f.effect = .disable;
        f.system = 6;
    } else if (eq(class, "containbreach")) {
        f.effect = .disable;
        f.system = 5;
    } else if (eq(class, "myotron")) {
        f.effect = .disable;
        f.system = 1;
    } else if (eq(class, "shieldh")) {
        f.effect = .disable;
        f.system = 3;
    } else if (eq(class, "repulsionwave") or eq(class, "rfield")) {
        f.effect = .disable;
        f.system = 2;
        f.force = ord.getFloat("repulsionForce") orelse 0;
    } else if (eq(class, "polerontorpedo")) {
        f.effect = .disable_random;
    } else if (eq(class, "remodulation")) {
        f.effect = .invincible;
    } else if (eq(class, "micro")) {
        f.effect = .drain;
        f.system = @intCast(std.math.clamp(ord.getInt("affectedSystem") orelse 7, 0, 255));
        f.rate = ord.getFloat("DrainRate") orelse 0;
        f.duration = ord.getFloat("DrainTime") orelse 0;
    } else if (eq(class, "shieldinv")) {
        f.effect = .vampire;
        f.system = 8;
        f.rate = ord.getFloat("drainRate") orelse 0;
        f.duration = life;
    } else if (eq(class, "borgbore")) {
        f.effect = .vampire;
        f.system = 7;
        f.rate = value;
        f.duration = ord.getFloat("duration") orelse life;
    } else if (eq(class, "esconverter")) {
        f.effect = .convert;
        f.rate = value;
        f.duration = life;
    } else if (eq(class, "deathchant")) {
        f.effect = .hyper;
        const keys = [_][]const u8{ "FireModifier", "RepairModifier", "TurnModifier", "DamageModifier", "SpeedModifier", "HitModifier" };
        for (keys, &f.mods) |k, *m| m.* = ord.getFloat(k) orelse 1;
    } else if (eq(class, "override")) {
        f.effect = .take_over;
    } else if (eq(class, "insanity")) {
        f.effect = .rabid;
    } else if (eq(class, "RomulanSpy") or eq(class, "clairvoyance") or eq(class, "CvoyantLink")) {
        f.effect = .share_sight;
        f.duration = @max(life, value);
    } else if (eq(class, "psiDisrupt")) {
        f.effect = .crew_disrupt;
        f.duration = life + 2;
    } else if (eq(class, "fedrepairteam")) {
        f.effect = .repair;
        f.amount = ord.getFloat("shieldsReturned") orelse 0;
    } else if (eq(class, "fedshieldemitter")) {
        f.effect = .add_shields;
        f.amount = 100;
    } else if (eq(class, "borgenergyemitter")) {
        f.effect = .add_energy;
        f.amount = value;
    } else if (eq(class, "PsychonicBlast")) {
        f.effect = .kill_crew;
        f.amount = ord.getFloat("percentage") orelse 0;
    } else if (eq(class, "KlingonCommandoTeam")) {
        f.effect = .board;
        f.amount = ord.getFloat("partySize") orelse 0;
    } else if (eq(class, "nanitesordnance")) {
        f.effect = .scramble;
    } else if (eq(class, "holoemitter")) {
        f.effect = .disguise;
    } else if (eq(class, "manheimeffect")) {
        f.effect = .clone;
        f.duration = ord.getFloat("effectTimer") orelse 30;
    } else if (eq(class, "transwarpdrive") or eq(class, "trans_rift")) {
        f.effect = .teleport;
    } else if (eq(class, "phaser") and ord.has("Radius") and std.mem.indexOf(u8, ord.name, "uantum") != null) {
        f.effect = .summon;
    } else if (eq(class, "utribeam")) {
        f.effect = .make_nebula;
        f.name = ord.getString("objectName") orelse "";
        f.radius = ord.getFloat("Radius") orelse 200;
    } else if (eq(class, "NebCreator")) {
        f.effect = .make_nebula;
        f.name = ord.getString("nebulaID") orelse "";
        f.duration = (ord.getFloat("growTime") orelse 0) + (ord.getFloat("stableTime") orelse 0) + (ord.getFloat("shrinkTime") orelse 0);
    } else if (eq(class, "nebulaflux")) {
        f.effect = .nebula_flux;
        f.amount = ord.getFloat("damage") orelse 0;
        f.radius = ord.getFloat("damage_range") orelse 0;
    } else if (eq(class, "gravmine")) {
        f.effect = .mine;
        f.amount = (ord.getFloat("slowPercent") orelse 0) / 100;
        f.radius = ord.getFloat("detectRadius") orelse 100;
        f.duration = life;
    } else if (eq(class, "fluxwave")) {
        f.effect = .toggle;
        f.toggle = .flux_wave;
        f.duration = ord.getFloat("duration") orelse 5;
        f.radius = (ord.getFloat("radius") orelse 0) * (ord.getFloat("maxScale") orelse 1);
    } else if (eq(class, "PDLBeam")) {
        f.effect = .toggle;
        f.toggle = .point_defense;
    } else if (eq(class, "accelcannon")) {
        f.effect = .planet_kill;
        f.amount = ord.getFloat("MaxCiviliansKilled") orelse 0;
        f.rate = ord.getFloat("MaxCrewMembersKilled") orelse 0;
    }
    return f;
}

/// Special weapons whose effect is in the weapon class itself (no
/// ordnance, or the ordnance does nothing of its own).
fn weaponEffect(obj: *const odf.Object, class: []const u8, sp: *Special) bool {
    const eq = std.ascii.eqlIgnoreCase;
    const wc = obj.getString("classLabel") orelse "";
    var f: EffectSpec = .{};
    if (eq(wc, "drones_weapon")) {
        // Drones::Simulate: a TimedDamageEffect from numDrones drones.
        f.effect = .dot;
        f.rate = (obj.getFloat("damageBase") orelse 0) * (obj.getFloat("numDrones") orelse 1);
        f.duration = obj.getFloat("duration") orelse 10;
        sp.need_target = true;
    } else if (eq(wc, "biopulse")) {
        // BioPulse: its damage stream (damageRate) at the target.
        f.effect = .dot;
        f.rate = obj.getFloat("damageRate") orelse 0;
        f.duration = 5;
        sp.need_target = true;
    } else if (eq(wc, "hologen_weapon")) {
        f.effect = .disguise;
        f.duration = 60;
        sp.need_target = true;
    } else if (eq(wc, "separatingweapon")) {
        // SeparatingWeapon::Simulate: the saucer and the battle bridge.
        f.effect = .separate;
        f.name = "fsaucer";
        f.name2 = "fbbridge";
        sp.need_target = false;
    } else if (eq(wc, "fusingweapon")) {
        f.effect = .fuse;
        f.name = obj.getString("fusedClass") orelse "";
        f.amount = obj.getFloat("fusingMetalCost") orelse 0;
        f.radius = @max(obj.getFloat("finalDistance") orelse 0, 600);
        sp.need_target = false;
    } else if (eq(wc, "wormholegen")) {
        f.effect = .mass_teleport;
        f.radius = 600;
        sp.need_target = true;
        sp.target_location = true;
    } else if (eq(wc, "quantumeffect")) {
        f.effect = .summon;
        f.name = obj.getString("shipID") orelse "";
        sp.need_target = false;
    } else if (eq(class, "tech_assim_beam")) {
        f.effect = .tech_assim;
        sp.need_target = true;
    } else if (eq(wc, "reflectweapon")) {
        f.effect = .toggle;
        f.toggle = .reflect;
        f.a = obj.getFloat("reflectionRatio") orelse 0;
        f.b = obj.getFloat("reflectHitOwnerRatio") orelse 0;
    } else if (eq(wc, "phasecloakdevice")) {
        // A cloak (PhaseCloakDevice derives from CloakingDevice) that
        // drains energyDrainRate a second.
        sp.kind = .cloak;
        sp.drain = obj.getFloat("energyDrainRate") orelse 0;
        return false;
    } else if (eq(wc, "rangedobjectaffector")) {
        f.effect = .toggle;
        f.period = @max(obj.getFloat("timeBetween") orelse 1, 0.1);
        f.radius = sp.range;
        switch (obj.getInt("affectorType") orelse 0) {
            // RangedObjectAffectorClass (0x662330): 0 CloakEnhancer,
            // 1 WeaponEnhancer, 2 SensorScrambler.
            1 => {
                f.toggle = .weapon_enhance;
                f.a = obj.getFloat("damageFactor") orelse 1;
                f.b = obj.getFloat("rangeFactor") orelse 1;
            },
            2 => {
                f.toggle = .sensor_scramble;
                f.a = obj.getFloat("percentReduction") orelse 0;
            },
            else => f.toggle = .cloak_enhance,
        }
    } else if (eq(wc, "PointDefenseLaser")) {
        f.effect = .toggle;
        f.toggle = .point_defense;
    } else if (eq(wc, "techassim")) {
        f.effect = .tech_assim;
        sp.need_target = true;
    } else return false;
    if (f.effect == .toggle) sp.need_target = false;
    sp.fx = f;
    return true;
}

fn loadSpecial(gpa: Allocator, db: *odf.Database, name: []const u8) !?Special {
    var obj = db.resolve(gpa, name) catch return null;
    defer odf.deinitObject(&obj, gpa);
    if (!(obj.getBool("special") orelse false)) return null;
    var sp: Special = .{
        .odf = name,
        .name = obj.getString("wpnName") orelse "",
        .effect_class = obj.getString("classLabel") orelse "",
        .cost = obj.getFloat("specialEnergyCost") orelse 0,
        .range = obj.getFloat("range") orelse 0,
        .cooldown = @max(obj.getFloat("shotDelay") orelse 1, 1),
        .need_target = obj.getBool("needTarget") orelse false,
        .target_location = obj.getBool("targetLocation") orelse false,
        .ignore_boarding = obj.getBool("ignoreValidAsTarget") orelse false,
    };
    if (obj.getString("ordName")) |ord_name| {
        if (db.resolve(gpa, ord_name)) |ord_const| {
            var ord = ord_const;
            defer odf.deinitObject(&ord, gpa);
            sp.effect_class = ord.getString("classLabel") orelse sp.effect_class;
            if (ord.getFloat("specialEnergyCost")) |c| sp.cost = @max(sp.cost, c);
            sp.duration = ord.getFloat("lifeSpan") orelse 0;
            if (std.ascii.eqlIgnoreCase(sp.effect_class, "ColonizerPod")) {
                sp.value = ord.getFloat("partySize") orelse 0;
                sp.pod_orbit = ord.getFloat("orbitRange") orelse 0;
                sp.trail_colour = @intFromFloat(std.math.clamp(ord.getFloat("shotColor") orelse 0, 0, 255));
                sp.trail_time = ord.getFloat("spriteDuration") orelse 0;
                if (ord.getString("shotGeometry")) |g| {
                    const base = if (std.ascii.endsWithIgnoreCase(g, ".sod")) g[0 .. g.len - 4] else g;
                    sp.model = gpa.dupe(u8, base) catch "";
                }
            }
            if (std.ascii.eqlIgnoreCase(sp.effect_class, "colonybm")) {
                // ColonizingBeamClass: `transferAmount` colonists over
                // `transferTime` seconds (in `rate`), the beam shown for
                // its `lifeSpan` (in `duration`).
                sp.value = ord.getFloat("transferAmount") orelse 0;
                sp.rate = ord.getFloat("transferTime") orelse 0;
                sp.cooldown = @max(sp.cooldown, sp.rate);
                sp.sprite = gpa.dupe(u8, ord.getString("Sprite") orelse "") catch "";
                sp.sprite_radius = ord.getFloat("Radius") orelse 4;
                sp.sprite_duration = ord.getFloat("spriteDuration") orelse 0;
            }
            sp.speed = ord.getFloat("shotSpeed") orelse 0;
            // Ordnance that leaves an object behind (ion storm).
            if (std.ascii.eqlIgnoreCase(sp.effect_class, "ionstorm_tp")) if (ord.getString("objectName")) |on| {
                sp.leaves = gpa.dupe(u8, on) catch "";
                if (db.resolve(gpa, on)) |left_const| {
                    var left = left_const;
                    defer odf.deinitObject(&left, gpa);
                    sp.value = left.getFloat("effectRadius") orelse 200;
                    sp.rate = left.getFloat("damageValue") orelse 70;
                    sp.duration = left.getFloat("lifeTimer") orelse 20;
                } else |_| {}
            };
            sp.fx = effectSpec(&ord, sp.effect_class);
            if (std.ascii.eqlIgnoreCase(sp.effect_class, "temporal")) {
                sp.value = ord.getFloat("Radius") orelse 0;
                if (ord.getString("shotGeometry")) |g| {
                    const base = if (std.ascii.endsWithIgnoreCase(g, ".sod")) g[0 .. g.len - 4] else g;
                    sp.model = gpa.dupe(u8, base) catch "";
                }
            }
            if (std.ascii.eqlIgnoreCase(sp.effect_class, "blackholecreator")) {
                var bh: BlackHoleSpec = .{};
                bh.radius = ord.getFloat("radius") orelse 0;
                bh.initial_scale = ord.getFloat("initialScale") orelse 0;
                bh.max_scale = ord.getFloat("maxScale") orelse 1;
                bh.expansion_time = @max(ord.getFloat("expansionTime") orelse 1, 0.01);
                bh.retraction_time = @max(ord.getFloat("retractionTime") orelse 1, 0.01);
                bh.visual_factor = ord.getFloat("visualFactor") orelse 1;
                bh.center_on_target = ord.getBool("centerEffectOnTarget") orelse false;
                if (ord.getString("shotGeometry")) |g| {
                    const base = if (std.ascii.endsWithIgnoreCase(g, ".sod")) g[0 .. g.len - 4] else g;
                    bh.model = gpa.dupe(u8, base) catch "";
                }
                sp.black_hole = bh;
            }
            if (weaponFrom(&obj, &ord, name, ord_name)) |w| sp.weapon = w;
        } else |_| {}
    }
    if (obj.getString("waveName") orelse obj.getString("wave_Effect")) |wn| if (db.resolve(gpa, wn)) |x_const| {
        var x = x_const;
        defer odf.deinitObject(&x, gpa);
        var b: Blast = .{ .damage = 0 };
        const range = obj.getFloat("waveRange") orelse sp.range;
        b.radius = range * (x.getFloat("radiusFactor") orelse 1);
        b.rate = x.getFloat("rate") orelse b.rate;
        b.texture = gpa.dupe(u8, x.getString("texture") orelse "") catch "";
        const col = x.getList("color");
        if (col.len >= 3) for (0..3) |k| {
            b.color[k] = odf.parseFloat(col[k].text) orelse b.color[k];
        };
        b.rays = @intCast(std.math.clamp(x.getInt("rays") orelse b.rays, 3, 256));
        b.fade_factor = x.getFloat("fadeFactor") orelse b.fade_factor;
        if (b.radius > 0) sp.wave = b;
    } else |_| {};
    const c = sp.effect_class;
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(c, "minebm") or eq(c, "resourceExtractionBeam")) return null;
    if (eq(c, "ColonizerPod") or eq(c, "colonybm")) {
        sp.kind = .colonize;
        sp.need_target = true;
    } else if (eq(c, "tractor_bm") or eq(c, "holding_bm")) {
        sp.kind = .hold;
        sp.need_target = true;
    } else if (eq(c, "shield_disruptor")) {
        sp.kind = .shield_disruptor;
        sp.need_target = true;
    } else if (eq(c, "selfdestruct")) {
        sp.kind = .self_destruct;
        sp.value = obj.getFloat("radius") orelse 300;
        sp.duration = obj.getFloat("timer") orelse 5;
    } else if (eq(c, "regeneration")) {
        sp.kind = .regeneration;
        sp.value = obj.getFloat("regenModifier") orelse 30;
    } else if (eq(c, "speed_boost")) {
        sp.kind = .speed_boost;
        sp.value = obj.getFloat("speedModifier") orelse 2;
        sp.duration = speed_boost_seconds;
    } else if (eq(c, "cloakingdevice")) {
        sp.kind = .cloak;
    } else if (eq(c, "ionstorm_tp")) {
        sp.kind = .ion_storm;
        sp.need_target = true;
        if (sp.value == 0) sp.value = 200;
        if (sp.rate == 0) sp.rate = 70;
        if (sp.duration == 0) sp.duration = 20;
    } else if (eq(c, "detectcloak")) {
        sp.kind = .detect_cloak;
        sp.duration = obj.getFloat("detectTimer") orelse 10;
    } else if (eq(c, "blackholecreator")) {
        sp.kind = .black_hole;
    } else if (eq(c, "temporal")) {
        sp.kind = .temporal;
        sp.need_target = true;
    } else if (weaponEffect(&obj, c, &sp)) {
        sp.kind = .effect;
    } else if (sp.fx.effect != .none) {
        sp.kind = .effect;
        const wc = obj.getString("classLabel") orelse "";
        if (eq(wc, "areacannon") or eq(wc, "areamissile")) {
            sp.area = .{
                .condition = obj.getInt("hitCondition") orelse 0,
                .max_targets = obj.getInt("maxTargets") orelse 0,
                .range = obj.getFloat("waveRange") orelse sp.range,
            };
            sp.need_target = false;
        } else sp.need_target = true;
    } else if (sp.weapon.ordnance.damage > 0) {
        sp.kind = .damage;
        sp.need_target = true;
    }
    return sp;
}

/// Null when the weapon or its ordnance is missing, does no damage, or is
/// a special weapon.
/// A mining beam (or a repair ship's, the same class) as drawn
/// (MiningBeam::Submit 0x57d1e0): its model
/// (`shotGeometry`) from the hardpoint to the target, scaled by
/// (`radiusScale`, `radiusScale`, length / `lengthScale`).
pub const MineBeam = struct {
    model: []const u8 = "",
    radius_scale: f32 = 1,
    length_scale: f32 = 1,
    /// The first of the weapon's hardpoints.
    hardpoint: []const u8 = "",
    /// The beam is fired every `period` seconds (the weapon's
    /// `shotDelay`) and each lasts `on` seconds (the ordnance's
    /// `lifeSpan`): mostly on, briefly off.
    period: f32 = 0,
    on: f32 = 0,
    /// The weapon's `range` and `fireSound`.
    range: f32 = 0,
    sound: []const u8 = "",
};

fn loadMineBeam(gpa: Allocator, db: *odf.Database, name: []const u8) ?MineBeam {
    var obj = db.resolve(gpa, name) catch return null;
    defer odf.deinitObject(&obj, gpa);
    const ord_name = obj.getString("ordName") orelse return null;
    var ord = db.resolve(gpa, ord_name) catch return null;
    defer odf.deinitObject(&ord, gpa);
    if (!std.ascii.eqlIgnoreCase(ord.getString("classLabel") orelse "", "minebm")) return null;
    const g = ord.getString("shotGeometry") orelse return null;
    const base = if (std.ascii.endsWithIgnoreCase(g, ".sod")) g[0 .. g.len - 4] else g;
    return .{
        .model = gpa.dupe(u8, base) catch return null,
        .radius_scale = ord.getFloat("radiusScale") orelse 1,
        .length_scale = @max(ord.getFloat("lengthScale") orelse 1, 0.01),
        .period = obj.getFloat("shotDelay") orelse 0,
        .on = ord.getFloat("lifeSpan") orelse 0,
        .range = obj.getFloat("range") orelse 0,
        .sound = gpa.dupe(u8, obj.getString("fireSound") orelse "") catch "",
    };
}

/// One entry of a per-target lookup (cLookup): the target class's ODF
/// name and the value against it.
pub const TargetChance = struct { odf: []const u8, value: f32 };

/// The ordnance's base damage against a target of class `target_odf`.
pub fn damageAgainst(o: *const Ordnance, target_odf: []const u8) f32 {
    for (o.damage_by_target) |c| if (sameOdf(c.odf, target_odf)) return c.value;
    return o.damage;
}

/// The weapon's hit chance against a target of class `target_odf`
/// (cLookup::Find, falling back to the default).
pub fn hitChanceAgainst(w: *const Weapon, target_odf: []const u8) f32 {
    for (w.hit_chances) |c| if (sameOdf(c.odf, target_odf)) return c.value;
    return w.hit_chance;
}

fn sameOdf(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(stripOdf(a), stripOdf(b));
}

fn stripOdf(s: []const u8) []const u8 {
    return if (s.len > 4 and std.ascii.eqlIgnoreCase(s[s.len - 4 ..], ".odf")) s[0 .. s.len - 4] else s;
}

/// ParameterDB::Get for a cLookup (0x535630): a default (`%g`), then
/// pairs of a quoted class name and its value.
fn parseLookup(arena: Allocator, tokens: []const odf.Token) Allocator.Error![]const TargetChance {
    var out: std.ArrayList(TargetChance) = .empty;
    var i: usize = 1;
    while (i + 1 < tokens.len) : (i += 2) {
        if (tokens[i].kind != .string) break;
        const v = odf.parseFloat(tokens[i + 1].text) orelse 0;
        try out.append(arena, .{ .odf = tokens[i].text, .value = v });
    }
    return out.items;
}

fn loadWeapon(gpa: Allocator, arena: Allocator, db: *odf.Database, name: []const u8) ?Weapon {
    var obj = db.resolve(gpa, name) catch return null;
    defer odf.deinitObject(&obj, gpa);
    // Special weapons (and the mining beam) are used on command.
    if (obj.getBool("special") orelse false) return null;
    const ord_name = obj.getString("ordName") orelse return null;
    var ord = db.resolve(gpa, ord_name) catch return null;
    defer odf.deinitObject(&ord, gpa);
    var w = weaponFrom(&obj, &ord, name, ord_name) orelse return null;
    if (w.ordnance.special_energy_cost > 0) return null;
    w.hit_chances = parseLookup(arena, obj.getList("hitChance")) catch &.{};
    w.ordnance.damage_by_target = parseLookup(arena, ord.getList("damageBase")) catch &.{};
    if (std.ascii.eqlIgnoreCase(w.ordnance.class_label, "artillery")) {
        // ArtilleryClass: `objectName` (the explosion) and `blastRadius`.
        var b: Blast = .{};
        const blast_radius = ord.getFloat("blastRadius") orelse 0;
        if (ord.getString("objectName")) |xname| if (db.resolve(gpa, xname)) |x_const| {
            var x = x_const;
            defer odf.deinitObject(&x, gpa);
            b.rate = x.getFloat("rate") orelse b.rate;
            b.radius = blast_radius * (x.getFloat("radiusFactor") orelse 1);
            b.damage = x.getFloat("damageBase") orelse 0;
            b.variance = x.getFloat("damageVariance") orelse 0;
            b.threshold = x.getFloat("damageThreshold") orelse b.threshold;
            b.shield_crew_modifier = x.getFloat("shieldCrewModifier") orelse 0;
            b.hull_crew_modifier = x.getFloat("hullCrewModifier") orelse 0;
            b.texture = x.getString("texture") orelse "";
            const col = x.getList("color");
            if (col.len >= 3) for (0..3) |k| {
                b.color[k] = odf.parseFloat(col[k].text) orelse b.color[k];
            };
            b.rays = @intCast(std.math.clamp(x.getInt("rays") orelse b.rays, 3, 256));
            b.fade_factor = x.getFloat("fadeFactor") orelse b.fade_factor;
        } else |_| {};
        if (b.damage <= 0 or b.radius <= 0) return null;
        w.ordnance.blast = b;
    }
    return w;
}

/// Three numbers (r g b fractions) under `key`, or null.
fn colourOf(obj: *const odf.Object, key: []const u8) ?[3]f32 {
    const e = obj.get(key) orelse return null;
    if (e.tokens.len < 3) return null;
    var c: [3]f32 = undefined;
    for (&c, e.tokens[0..3]) |*v, t| v.* = odf.parseFloat(t.text) orelse return null;
    return c;
}

fn weaponFrom(obj: *const odf.Object, ord: *const odf.Object, name: []const u8, ord_name: []const u8) ?Weapon {
    var w: Weapon = .{
        .odf = name,
        .name = obj.getString("wpnName") orelse "",
        .class_label = obj.getString("classLabel") orelse "",
        .range = obj.getFloat("range") orelse 0,
        .fire_sound = obj.getString("fireSound") orelse "",
        .shot_delay = @max(obj.getFloat("shotDelay") orelse 1, dt_min),
        .hit_chance = obj.getFloat("hitChance") orelse 1,
        // Weapon::mWillShotHit (0x66fb30): WeaponClass +0x1ec/+0x1f0
        // go with the owner's speed, +0x1f4/+0x1f8 with the target's.
        .shooter_moving_modifier = obj.getFloat("impulseToHitModifier") orelse 0,
        .shooter_stopped_modifier = obj.getFloat("stopToHitModifier") orelse 0,
        .target_moving_modifier = obj.getFloat("toHitImpulseModifier") orelse 0,
        .target_stopped_modifier = obj.getFloat("toHitStopModifier") orelse 0,
        .ordnance = .{
            .odf = ord_name,
            .class_label = ord.getString("classLabel") orelse "",
            .damage = ord.getFloat("damageBase") orelse 0,
            .damage_variance = ord.getFloat("damageVariance") orelse 0,
            .speed = ord.getFloat("shotSpeed") orelse 1e6,
            .life_span = ord.getFloat("lifeSpan") orelse 1,
            .special_energy_cost = ord.getFloat("specialEnergyCost") orelse 0,
            .sprite = ord.getString("Sprite") orelse "",
            .sprite_radius = ord.getFloat("Radius") orelse ord.getFloat("radius") orelse 4,
            .sprite_duration = ord.getFloat("spriteDuration") orelse 0,
            .length = ord.getFloat("Length") orelse 0,
            .flare_sprite = ord.getString("flareSprite") orelse "",
            .shot_colour = if (ord.getFloat("shotColor")) |c| @as(u8, @intFromFloat(std.math.clamp(c, 0, 255))) else null,
            .flare_radius_multiplier = ord.getFloat("flareRadiusMultiplier") orelse 1,
            .travel_time_fraction = ord.getFloat("travelTimeFraction") orelse 0,
            .light_colour = colourOf(ord, "lightColor"),
            .light_falloff_start = ord.getFloat("lightFalloffStart") orelse 100,
            .light_falloff_range = ord.getFloat("lightFalloffRange") orelse 5,
            .damage_threshold = ord.getFloat("damageThreshold") orelse 1e9,
            .shield_crew_modifier = ord.getFloat("shieldCrewModifier") orelse 0,
            .hull_crew_modifier = ord.getFloat("hullCrewModifier") orelse 0,
            .ignore_shield = ord.getBool("ignoreShield") orelse false,
            .shield_geometry = ord.getString("shieldGeometryName") orelse "",
            .shield_duration = ord.getFloat("shieldDuration") orelse 0.8,
        },
    };
    if (obj.getBool("restrictFireArc") orelse false) w.fire_arc = obj.getFloat("fireArc");
    // Artillery's damage is its explosion's (loadWeapon reads it).
    const artillery = std.ascii.eqlIgnoreCase(w.ordnance.class_label, "artillery");
    if (w.range <= 0 or (w.ordnance.damage <= 0 and !artillery)) return null;
    return w;
}

/// Shortest allowed shot delay (one 10 Hz tick).
const dt_min: f32 = 0.1;

const testing = std.testing;

test "type from an ODF with includes and a physics file" {
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    try db.add("craft.odf", "ships", "classLabel = \"craft\"\nship = 1\n");
    try db.add("destroy.odf", "ships", "#include \"craft.odf\"\nshipclass = \"destroyer\"\nphysicsFile = \"phys.odf\"\ntrekPhysicsFile = \"trekphys.odf\"\nenginesHitPoints = 10\n");
    try db.add("xdest.odf", "ships", "#include \"destroy.odf\"\nunitName = \"Test Class\"\nrace = \"federation\"\n" ++
        "dilithiumCost = 140\ncrewCost = 80\nmaxHealth = 100\nenginesHitPoints = 20\nweapon1 = \"a\"\nweapon2 = \"b\"\n");
    try db.add("phys.odf", "other", "impulseSpeed = 140\nturnOmega = 0.9;\n");
    try db.add("trekphys.odf", "other", "impulseSpeed = 90\n");
    try db.add("gun.odf", "weapons", "ordName = \"guno\"\nwpnName = \"Gun\"\nrange = 500\nshotDelay = 2\nhitChance = 0.5\nrestrictFireArc = 1\nfireArc = 1.5\n");
    try db.add("guno.odf", "weapons", "damageBase = 12\ndamageVariance = 2\nshotSpeed = 300\n");
    try db.add("xarmed.odf", "ships", "#include \"xdest.odf\"\nweapon1 = \"gun\"\nweaponHardpoints1 = \"hp01\" \"hp02\"\n");
    try db.add("moonres.odf", "other", "amtDilithium = 5000\nminingRate = 12\n");
    try db.add("moon.odf", "other", "classLabel = \"scrap\"\nhas_resource = 1\nresource = \"moonres\"\n");
    try db.add("freighter.odf", "ships", "#include \"craft.odf\"\nminer = 1\ncanAttack = 0\nmaxDilithium = 150\nresourcesCanHandle = \"dilithium\" \"latinum\"\nweapon1 = \"gun\"\n");
    try db.add("mine.odf", "stations", "classLabel = \"mining\"\ndilithiumTransferRate = 15\nresourcesCanHandle = \"dilithium\"\nbuildItem0 = \"freighter\"\n");
    try db.add("sbase.odf", "stations", "classLabel = \"starbase\"\nmaxHealth = 6000\n");

    var table = Table.init(testing.allocator, &db);
    defer table.deinit();
    const t = try table.get("XDest.odf");
    try testing.expectEqual(Kind.ship, t.kind);
    // Models and icons are looked up by this name: no extension.
    try testing.expectEqualStrings("XDest", t.odf);
    try testing.expectEqualStrings("Test Class", t.unit_name);
    try testing.expectEqualStrings("destroyer", t.ship_class);
    try testing.expectEqual(@as(f32, 140), t.costs.dilithium);
    try testing.expectEqual(@as(f32, 100), t.max_health);
    try testing.expectEqual(@as(f32, 20), t.subsystems[@backingInt(Subsystem.engines)]);
    try testing.expectEqual(@as(u8, 2), t.weapon_count);
    try testing.expectEqual(@as(f32, 140), t.movement.max_speed);
    try testing.expect(t == try table.get("xdest"));
    // Slower Physics: the trek physics file.
    var trek = Table.init(testing.allocator, &db);
    defer trek.deinit();
    trek.options.trek_physics = true;
    try testing.expectEqual(@as(f32, 90), (try trek.get("xdest")).movement.max_speed);

    try testing.expectEqual(Kind.starbase, (try table.get("sbase")).kind);
    try testing.expect(!(try table.get("sbase")).movement.canMove());
    try testing.expect((try table.get("nothing")).missing);

    // xdest's weapons "a" and "b" do not exist; xarmed replaces weapon1.
    try testing.expectEqual(@as(usize, 0), t.weapons.len);
    const armed = try table.get("xarmed");
    try testing.expectEqual(@as(usize, 1), armed.weapons.len);
    const w = armed.weapons[0];
    try testing.expectEqual(@as(f32, 500), w.range);
    try testing.expectEqual(@as(u8, 2), w.hardpoints);
    try testing.expectEqual(@as(f32, 1.5), w.fire_arc.?);
    try testing.expectEqual(@as(f32, 12), w.ordnance.damage);
    try testing.expect(!w.ordnance.instant());

    const moon = try table.get("moon");
    try testing.expectEqual(@as(f32, 5000), moon.resource.?.amounts[0]);
    const fr = try table.get("freighter");
    try testing.expectEqual(@as(f32, 150), fr.miner.?.capacity[0]);
    try testing.expectEqual(@as(usize, 0), fr.weapons.len);
    try testing.expectEqual(@as(f32, 0), fr.dock_rates[0]);
    const mine = try table.get("mine");
    try testing.expectEqual(@as(f32, 15), mine.dock_rates[0]);
    try testing.expectEqual(@as(f32, 0), mine.dock_rates[1]);
    try testing.expectEqualStrings("freighter", mine.build_items[0]);
}

/// `possibleCraftNames = "A" "B" ...` (strings, possibly over several
/// lines).
fn craftNames(arena: Allocator, obj: *const odf.Object) Allocator.Error![]const []const u8 {
    const toks = obj.getList("possibleCraftNames");
    if (toks.len == 0) return &.{};
    const out = try arena.alloc([]const u8, toks.len);
    for (toks, out) |t, *o| o.* = try arena.dupe(u8, std.mem.trim(u8, t.text, "\""));
    return out;
}

test "hitChance lookup: a default, then quoted classes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const toks = [_]odf.Token{
        .{ .kind = .bare, .text = "0.8" },
        .{ .kind = .string, .text = "fscout" },
        .{ .kind = .bare, .text = "0.3" },
        .{ .kind = .string, .text = "kbird.odf" },
        .{ .kind = .bare, .text = "1.0f" },
    };
    const list = try parseLookup(arena_state.allocator(), &toks);
    const w: Weapon = .{ .odf = "w", .hit_chance = 0.8, .hit_chances = list };
    try std.testing.expectEqual(@as(f32, 0.3), hitChanceAgainst(&w, "FSCOUT.odf"));
    try std.testing.expectEqual(@as(f32, 1), hitChanceAgainst(&w, "kbird"));
    try std.testing.expectEqual(@as(f32, 0.8), hitChanceAgainst(&w, "fcruise"));
}
