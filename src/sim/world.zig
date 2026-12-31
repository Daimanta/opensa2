//! Deterministic simulation core (phase 3 foundation).
//!
//! Fixed tick (`tick_rate` Hz), state advanced only by `step`, and a state
//! hash per tick so runs can be compared (lockstep multiplayer and replays
//! need identical results everywhere). Positions are Storm3D map space as
//! stored in BZN files (x/z ground plane, y up).
//!
//! Movement is a first approximation from the ODF physics files: ships turn
//! towards their target at `turnOmega` rad/s, accelerate at `forwardAccel`
//! x `impulseSpeed` per second up to `impulseSpeed`, and stop on arrival.
//! The original's "smooth" physics (inertia, banking, path planning) is
//! still to be reverse-engineered.
//!
//! Combat is likewise a first approximation: armed objects pick the
//! nearest enemy (another non-neutral team) in range, each weapon mount
//! fires every `shotDelay` seconds at targets inside its range and arc,
//! rolls `hitChance` (with the moving/stopped modifiers), and does
//! `damageBase` +- `damageVariance`. Phasers (very fast ordnance) hit
//! instantly; torpedoes fly and home.
//!
//! Damage model (from the ODF keys; the exact rules are assumptions):
//! shields (`maxHealth`) absorb damage first and recharge at `shieldRate`
//! once no hit has landed for `shieldDelay` seconds and the shield
//! generator works. Damage above the ordnance's `damageThreshold` absorbed
//! by shields kills `shieldCrewModifier`% of the crew per point. With the
//! shields down each hit goes to one part, chosen by the `*HitPercent`
//! chances: the hull (also `maxHealth` points; at 0 the object is
//! destroyed, and `hullCrewModifier`% crew dies per point), a subsystem
//! (engines, life support, weapons, shield generator, sensors; at 0 it
//! stops working and repairs one point per `*RepairTime` seconds) or the
//! crew. Without engines a ship cannot move, without weapons it cannot
//! fire, without life support it loses `lifeSupportLoss`% crew per second,
//! and without crew it does nothing.
//!
//! Economy: each team has resources (`economy.zig`). Builders (starbases,
//! shipyards) queue items from their `buildItemN` list, paying the cost up
//! front; an item appears next to its builder after `buildTime` seconds.
//! Freighters mine dilithium moons (`miningRate` per second up to
//! `maxDilithium`) while circling them, then fly into the nearest own mining
//! station and unload at its `dilithiumTransferRate`.
//!
//! Construction ships (movable builders) fly to a
//! site, place the station there and build it over its `buildTime`; until
//! finished it cannot fire, build or dock. Crew growth, latinum, metal and
//! biomatter income are not done yet.
//!
//! World keeps the state, setup, `step` and the hash; its methods are
//! in one file per topic (movement, teams, orders, production, combat,
//! specials, groups, colonize, crew, repair, mining, environment,
//! ferengi, trade, wormholes), each named in World so they are called as
//! `world.method()`.

const std = @import("std");
const fmath = @import("fmath.zig");
const Allocator = std.mem.Allocator;
const odf = @import("../formats/odf.zig");
const bzn = @import("../formats/bzn.zig");
const tt = @import("../formats/tt.zig");
pub const types = @import("types.zig");
pub const aip = @import("aip.zig");
pub const economy = @import("economy.zig");
pub const formation = @import("formation.zig");
pub const Resources = economy.Resources;
pub const skirmish = @import("skirmish.zig");
pub const nav = @import("nav.zig");
pub const placement = @import("placement.zig");
pub const ai = @import("ai.zig");
pub const strategic = @import("strategic.zig");
pub const aigoals = @import("aigoals.zig");
pub const aibuild = @import("aibuild.zig");
pub const debrief = @import("debrief.zig");
pub const techtext = @import("techtext.zig");
const movement_mod = @import("movement.zig");
const teams_mod = @import("teams.zig");
const orders_mod = @import("orders.zig");
const production_mod = @import("production.zig");
const combat_mod = @import("combat.zig");
const specials_mod = @import("specials.zig");
const groups_mod = @import("groups.zig");
const colonize_mod = @import("colonize.zig");
const crew_mod = @import("crew.zig");
const repair_mod = @import("repair.zig");
const mining_mod = @import("mining.zig");
const environment_mod = @import("environment.zig");
const ferengi_mod = @import("ferengi.zig");
const trade_mod = @import("trade.zig");
const wormholes_mod = @import("wormholes.zig");

/// RTS_CFG.h: ships warp for moves longer than cfg_MIN_MOVE_WARP_DISTANCE
/// and drop out of warp within cfgTOO_CLOSE_TO_WARP of the destination.
/// Races by index (`World.team_race`, ai.State.race).
pub const race_names = [_][]const u8{ "federation", "klingon", "romulan", "borg", "cardassian", "species8472" };
pub const race_borg: u8 = 3;
pub const race_8472: u8 = 5;
pub const no_race: u8 = 255;

pub fn raceIndex(race: []const u8) u8 {
    for (race_names, 0..) |r, i| if (std.ascii.eqlIgnoreCase(r, race)) return @intCast(i);
    return no_race;
}

/// What the comm panel can give (CommDisplay's Transfer classes).
pub const GiveKind = enum { dilithium, metal, crew, latinum, biomatter };

pub const min_warp_distance: f32 = 1100;
pub const drop_warp_distance: f32 = 800;

/// Build queue length per builder.
/// Producer::PushBuildQueueItem (0x4b7930) takes at most 10 items
/// (Producer +0x274); ShipDisplay checks the same limit.
pub const max_queue = 10;

pub const MineState = enum(u8) { off, to_moon, mining, to_dock, unloading };

/// How an object's model animation plays (ST3D_Instance flags): off
/// (first frame), looping, once forward or once backward, since `since`
/// (a tick).
pub const AnimPlay = struct {
    mode: enum(u8) { first, loop, once, back } = .first,
    since: u64 = 0,
};

/// A construction ship's current job.
/// Alert level (the game's GREEN_ALERT, YELLOW_ALERT, RED_ALERT): green
/// holds fire unless ordered, yellow fires at hostiles in range, red also
/// goes after them as far as the movement autonomy allows.
pub const Alert = enum(u8) { green, yellow, red };
/// Movement autonomy (MOVE_LOW/MED/HIGH): how far a ship on red alert
/// goes after targets on its own: not at all, within
/// `medium_autonomy_tether` of its post, or anywhere it can see.
pub const Autonomy = enum(u8) { low, medium, high };
/// Special weapon autonomy (SPECIAL_WEAPON_AUTONOMY_NONE/MED/HIGH).
pub const SpecialAutonomy = enum(u8) { none, medium, high };

/// What a cargo ship carries (CargoShip's cargo types 0-3, and 6: trade
/// goods, the default).
pub const TradeCargo = enum(u8) { dilithium, latinum, metal, crew, goods };

/// A cargo ship's trade route state.
pub const TradeLeg = enum(u8) { off, to_start, loading, to_goal, unloading };

/// A hit for the visuals: `shield` when the shields took (some of) it
/// (`Bullet::Simulate` and friends create a ShieldHit then),
/// `shields_down` when they collapsed (`Craft::ShieldsDown`, xshlddie).
/// A build that could not start for want of a resource (Producer::
/// StartBuild 0x4b8180 has the computer voice say so): the host
/// announces it.
pub const Shortfall = struct {
    team: i32,
    builder: u32,
    what: enum(u8) { dilithium, officers, crew, latinum, metal, biomatter },
};

/// ComputerVoice topics (ComputerVoice::s_eventName 0x6f5108): the
/// events.dat events the computer voice says. Named as the events.
pub const Topic = enum {
    ShipConstructionBegin,
    ShipConstructionComplete,
    FacilityConstructionBegin,
    FacilityConstructionComplete,
    ResearchBegin,
    ResearchComplete,
    ConstructionCancelled,
    ResearchCancelled,
    BaseUnderAttack,
    EnemyEngaged,
    PlanetAttack,
    PlanetaryShields,
    ColonizeStarted,
    PlanetColonized,
    ColonyLost,
    PlanetConquered,
    EnteringDangerousNebula,
    NebulaDeathImminent,
    SelfDestructBegun,
    ShipUpgradeBegin,
    ShipUpgradeComplete,
    ShipUpgradeCancelled,
    MoonDepleted,
    LatinumNebulaDepleted,
    PlanetDepleted,
    SelfDestructCancel,
    BlackHoleCreatorWarning,
    TemporalDisplacementWarning,
    /// Topic 0x12: a station cannot go where it was ordered.
    CantBuildThere,
};

/// Something the computer voice says (ComputerVoice::Say with an object:
/// GameEvent::TriggerEvent at its position, for its team, in its race's
/// voice). Presentation only; cleared each step.
pub const Announcement = struct {
    topic: Topic,
    team: i32,
    at: [3]f32,
    /// Whose race speaks (0: the team's).
    entity: u32 = 0,
};

pub const Hit = struct {
    target: u32,
    from: ?[3]f32 = null,
    shield: bool = false,
    shields_down: bool = false,
    geometry: []const u8 = "",
    duration: f32 = 0.8,
    /// Something got past the shields to a system, the crew or the hull
    /// (Craft::DamageAlloc then sparks at the hit: SYSTEM_EXPLOSION_*).
    hull: bool = false,
};

/// An ion storm left by a special weapon: harms every ship and station
/// inside `radius` by `rate` a second until `life` runs out. `delay` is
/// the torpedo's flight time before it forms.
/// A Ferengi scavenger's errand (SalvageProcess): home is where it came
/// in, off the map; it fetches a derelict and tows it there.
pub const Salvage = struct {
    home: [3]f32,
    /// The derelict it is after or towing.
    target: ?u32 = null,
    towing: bool = false,
    /// Already sent home once without getting there.
    sent_home: bool = false,
    /// Next tick it looks for a derelict (every 5 s).
    next_look: u64 = 0,
    /// The towed craft's place relative to the scavenger.
    tow_offset: [3]f32 = .{ 0, 0, 0 },
};

/// A Ferengi cargo ship's run (TraderProcess): from its off-map home to a
/// trading station with trade goods loaded there, and home again.
pub const FerengiTrade = struct {
    home: [3]f32,
    station: u32 = 0,
    leg: enum { idle, to_station, unloading, to_home } = .idle,
    /// Trade goods aboard.
    amount: f32 = 0,
};

/// TraderProcess::mTradingStationNeedsFerengi: a station is visited again
/// cfgTSTATION_TIME_BETWEEN_FERENGI (60) seconds after the last visit,
/// plus cfgKILL_FERENGI_TIME_ADD (5) for each Ferengi its team killed
/// (not counted in opensa2). TraderProcess::Stop: home within 100.
pub const ferengi_station_interval: f32 = 60;
pub const ferengi_trader_home_reach: f32 = 100;
pub const trader_odf = "zfercarg";

/// The Ferengi manager (AIFerengi, g_ferengiTraders).
pub const Ferengi = struct {
    /// GameSetup::isFerengiAllowed (SetupDefaultGame turns it on).
    allowed: bool = true,
    /// FerengiCanSteal.
    can_steal: bool = true,
    /// FerengiCanTrade.
    can_trade: bool = true,
    /// Seconds to the next pass; the first runs at once.
    countdown: f32 = 0,
    /// Scavengers left to send this game.
    budget: u32 = 100,
};

/// AIFerengi: a pass every 15 s; at most 20 scavengers in the game.
pub const ferengi_interval: f32 = 15;
pub const max_scavengers = 20;
/// SalvageProcess: a look for derelicts every 5 s; home within 50; gives
/// up below 25% health.
pub const salvage_look_ticks: u64 = 5 * tick_rate;
pub const salvage_home_reach: f32 = 50;
pub const scavenger_odf = "zferscav";

/// A special weapon ordered at a target out of its range
/// (CraftProcess::FireCommandedSpecialWeapon, from Attack): the ship goes
/// after the target and fires it once in range.
pub const PendingSpecial = struct { index: u8, target: u32 };

/// A black hole left by a black hole generator (BlackHoleCreator
/// 0x573980): `scale` grows to the spec's maximum, holds, shrinks, and it
/// is gone once back at the initial scale. Every craft whose centre is
/// within radius x scale on the map plane takes the ordnance's damage a
/// second.
pub const BlackHoleFx = struct {
    at: [3]f32,
    scale: f32,
    expanding: bool = true,
    hold: f32 = 0,
    spec: types.BlackHoleSpec,
    ordnance: types.Ordnance,
    owner: u32,
};

/// A temporal displacement's visual (the ordnance stays for its
/// `lifeSpan`): its model at the point, as wide as the radius.
pub const TemporalFx = struct {
    at: [3]f32,
    radius: f32,
    life: f32,
    model: []const u8 = "",
};

/// A drain between crafts (TimedDrain, VampireEffect, ConvertEffect):
/// `rate` a second of `from` (7 crew, 8 shields, 9 special energy) taken
/// from `target`, and given as `to` to `owner` when there is one.
pub const Drain = struct {
    target: u32,
    owner: u32 = 0,
    from: u8,
    to: u8 = 0,
    rate: f32,
    timer: f32,
};

/// A mine (MineLayer): slows the first enemy craft within `radius`.
/// An effect ordnance in flight: it lands on `target` when it gets
/// there (point defense can shoot it down first).
pub const SpecialShot = struct {
    owner: u32,
    target: u32,
    position: [3]f32,
    speed: f32,
    life: f32,
    fx: types.EffectSpec,
    /// Its look: the ordnance's sprite.
    sprite: []const u8 = "",
    sprite_radius: f32 = 0,
};

pub const Mine = struct {
    at: [3]f32,
    team: i32,
    radius: f32,
    slow: f32,
    life: f32,
};

pub const Storm = struct {
    position: [3]f32,
    radius: f32,
    rate: f32,
    life: f32,
    delay: f32 = 0,
    team: i32 = 0,
    /// The storm object's ODF (visuals).
    odf: []const u8 = "",
    /// Seconds since it formed (visuals).
    age: f32 = 0,
};
/// Attack pattern while a target is in range (SET_ATTACK_MODE, the game's
/// CraftProcess dogfights): direct holds position and fires; circle orbits
/// the target in 45-degree steps; cloverleaf swings out to 1.1x weapon
/// range and back past the target, a lobe at a time; flyby runs through
/// to 0.8x weapon range beyond the target and back.
pub const AttackMode = enum(u8) { direct, circle, cloverleaf, flyby };

/// Standing orders that keep a ship busy.
pub const Duty = enum(u8) { none, guard, patrol, scout, hunt, decommission, transport, repair, mend, wormhole, colonize, route, land, special };

/// Dry-dock repair per second at a repair facility (Craft::DryDockRepairShip
/// with the facility's factor 1): hull, each subsystem, and crew taken from
/// the team. Repair ships work at their `repairRate` times these.
pub const dry_dock_hull: f32 = 100;
pub const dry_dock_systems: f32 = 50;
pub const dry_dock_crew: f32 = 20;
/// How close a ship docks at a facility or a repair ship works (beyond
/// both radii; RepairShipProcess::mRepairing uses 50).
pub const repair_reach: f32 = 50;
/// Repair ships look for work this often (LookForRepairTargets).
pub const repair_look_interval: f32 = 4;
/// Computer players send ships below this hull fraction to repair (a
/// guess).
/// CraftProcess::sk_MEDIUM_AUTONOMY_TETHER_DISTANCE.
pub const medium_autonomy_tether: f32 = 400;
/// CraftProcess::sk_CLOSE_ENOUGH_TO_GOAL.
pub const close_enough_to_goal: f32 = 30;
/// RTS_CFG.h transporter settings: range beyond both ships' radii, seconds
/// between parties, seconds for a party to reach an enemy, crew per party
/// (TRANSPORTER_MAX). A ship needs more than `transporter_min_crew` crew
/// (the game's Craft::CanStartTransportingTo) and an enemy's shields must
/// be down (below 0.01).
pub const transporter_range: f32 = 500;
/// CraftProcess::sk_ATTACK_BUFFER (0x6ae918): the least margin inside
/// weapon range an attacker closes to.
pub const attack_buffer: f32 = 50;
pub const transporter_delay: f32 = 1;
pub const transporter_action_delay: f32 = 1;
pub const transporter_party: f32 = 5;
pub const transporter_min_crew: f32 = 9;
/// Seconds a boarding party's team sees the boarded ship.
pub const boarders_vision: f32 = 5;
/// Defenders fight at this multiple of their strength (BoardingParty::Act).
pub const boarding_defence: f32 = 1.5;

/// A boarding party on its way to an enemy ship.
pub const BoardingParty = struct {
    target: u32,
    team: i32,
    /// The sender's race; a captured ship takes it (BoardingParty+0xb8).
    race: []const u8 = "",
    size: f32,
    /// The attackers' strength: their race's boarding strength times their
    /// ship's boarding party strength.
    strength: f32,
    timer: f32,
};

/// Crew status: green, yellow and red below the race's crew fractions.
pub const CrewStatus = enum { green, yellow, red };
/// RTS_CFG.h DECONSTRUCT_PERCENT_TIME: recycling takes this fraction of
/// the build time.
pub const deconstruct_fraction: f32 = 0.3;
/// Share of dilithium and metal refunded on recycling. Shipyards can set
/// dilithium/metalRecyclingFraction (only the Borg recycler does); the
/// default for the others is not known yet.
pub const default_recycle_fraction: f32 = 0.5;
/// How close a guard stays to what it guards (not found in the game's
/// files; a guess).
pub const guard_distance: f32 = 250;

/// Distance at which a decommissioned ship docks at its recycling yard
/// (a guess).
pub const recycle_reach: f32 = 350;

/// A group moving in formation (the game's FormationManager): it first
/// forms up around the leader, then travels with the leader held to the
/// slowest ship's speed and the others keeping their slots relative to it,
/// and ends in formation at the target.
pub const FormationGroup = struct {
    pub const max = 32;
    members: [max]u32 = undefined,
    /// Each member's slot offset in the formation's frame (x right, y up,
    /// z forward; world units). Member 0 leads.
    offsets: [max][3]f32 = undefined,
    n: u8 = 0,
    target: [3]f32,
    forward: [2]f32,
    phase: enum { form, travel } = .form,
    /// Seconds in the current phase.
    timer: f32 = 0,
    active: bool = true,
    /// Attacking this entity in formation (0: moving): the leader
    /// (CraftProcess +0xac, the commander) fights, the others keep their
    /// slots around it (PerformManeuvers -> MaintainFormationLocation).
    attack: u32 = 0,
};
/// Forming up gives up after this many seconds (a guess).
pub const form_up_timeout: f32 = 15;
/// A follower counts as in its slot within this distance (a guess).
pub const slot_tolerance: f32 = 60;

/// A construction event for the presentation (the cinematic camera).
pub const BuildEvent = struct {
    /// `embryo_begin` / `embryo_cancel`: a Species 8472 embryo starts or
    /// stops growing (Evolver::StartBuild / CancelBuild); its finish is
    /// `produced` with the embryo as the builder.
    kind: enum { started, finished, produced, embryo_begin, embryo_cancel },
    builder: u32,
    object: u32,
};

pub const Job = struct {
    object_type: *const ObjectType,
    site: [3]f32,
    /// The station once placed.
    station: ?u32 = null,
    /// A planet base's planet and angle around it.
    orbit: ?Orbit = null,
    /// Paid once the ship reached the site (ConstructionRig::StartBuild).
    paid: bool = false,
};

/// A planet base circling its planet (PlanetMiningBase): `angle` is the
/// direction from the planet, (sin, cos) on x and z.
pub const Orbit = struct {
    planet: u32,
    angle: f32,
};

/// Planet bases (PlanetMiningBaseClass, 0x4a9cf0-0x4aa0e0): a click
/// picks a planet within its bounding radius + 85 (searching a 300 box
/// around the click); the base goes 75 beyond the bounding radius, on the
/// side facing the construction ship: GetRealBuildPosition (0x4a9e10)
/// takes the angle from the planet's centre to the builder's position
/// (GetOrbitalOmega 0x4b6f70, GetOrbitalPosition 0x4b6f90).
pub const planet_pick_margin: f32 = 85;
pub const planet_pick_box: f32 = 300;
pub const orbit_gap: f32 = 75;

pub const PlanetSite = struct {
    planet: u32,
    angle: f32,
    site: [3]f32,
    /// False when the planet has no metal or already has a base (or one
    /// on its way).
    ok: bool,
};

/// How close a construction ship must be to its site to place the station.
pub const construct_reach: f32 = 150;
/// How far beyond a planet's surface an orbital station still works.
pub const orbital_reach: f32 = 500;

pub const tick_rate = 10;
pub const dt: f32 = 1.0 / @as(f32, tick_rate);

pub const Movement = types.Movement;
pub const ObjectType = types.ObjectType;

/// Weapon mounts tracked per entity; extra mounts are ignored.
pub const max_mounts = 12;
pub const max_specials = 8;

pub const Entity = struct {
    id: u32,
    odf: []const u8,
    label: []const u8,
    team: i32,
    position: [3]f32,
    /// Yaw in radians; 0 = facing +z.
    heading: f32,
    /// Nose up (+) or down (-), radians: towards the height it is moving
    /// to (cSmoothControl::ServoDirection 0x4bc710 servoes the pitch to
    /// the direction of travel), level otherwise.
    pitch: f32 = 0,
    speed: f32 = 0,
    movement: Movement,
    /// Null for entities made without an ODF (tests).
    object_type: ?*const ObjectType = null,
    /// Hull points (out of the type's `maxHealth`).
    health: f32 = 0,
    shields: f32 = 0,
    /// Subsystem hit points, in `types.Subsystem` order.
    systems: [5]f32 = @splat(0),
    crew: f32 = 0,
    /// Seconds until shields may recharge again.
    shield_wait: f32 = 0,
    /// Subsystems knocked out (bit per `types.Subsystem`): set at 0 hit
    /// points, cleared once fully repaired.
    offline: u8 = 0,
    /// Current waypoint (the next point steered at), if any.
    target: ?[3]f32 = null,
    /// Final destination of the current move; waypoints after `target` are
    /// in `World.paths`.
    goal: ?[3]f32 = null,
    /// Moving at warp speed.
    warping: bool = false,
    /// The current move was ordered at warp (Alt+right-click); cleared
    /// when the move ends.
    warp_ordered: bool = false,
    alert: Alert = .red,
    move_autonomy: Autonomy = .medium,
    /// Off until the player turns it on (CraftProcess's constructor
    /// 0x42e5f3); computer players' craft have it high.
    special_autonomy: SpecialAutonomy = .none,
    /// Standing order and its target (entity id) or points.
    duty: Duty = .none,
    duty_target: u32 = 0,
    /// Where a ship routed through a wormhole goes once out of it.
    after_wormhole: ?[3]f32 = null,
    duty_points: [2][3]f32 = .{ .{ 0, 0, 0 }, .{ 0, 0, 0 } },
    duty_leg: u8 = 0,
    duty_timer: f32 = 0,
    /// Where the ship stands when idle; medium autonomy keeps it near.
    post: ?[3]f32 = null,
    /// Moved in one jump (a script's SetPosition): a frontend that
    /// interpolates between ticks should snap, then clear this. Not part
    /// of the simulation state.
    teleported: bool = false,
    /// Race taken over by capture (GameObject::SwapRaceAndTeam, called by
    /// BoardingParty::mTakePossession); null: the ODF's `race`. Campaign
    /// models are tinted by race, so a captured ship turns the captor's
    /// colour.
    race_override: ?[]const u8 = null,
    /// The current goal is the ship's own (pursuit, return to post, a
    /// duty), not a move order.
    self_goal: bool = false,
    /// Shipyards: where newly built ships go.
    rally: ?[3]f32 = null,
    /// Removed by recycling (no explosion).
    recycled: bool = false,
    /// Leaving the building that made it (OutputQueueManager): its id,
    /// the point past which it is out, its way out and where it goes
    /// then.
    exit_from: u32 = 0,
    exit_point: [3]f32 = .{ 0, 0, 0 },
    exit_dir: [3]f32 = .{ 0, 0, 1 },
    exit_goal: ?[3]f32 = null,
    /// Repair trips: when it joined the facility's queue (its place in
    /// line) and how far into the dock it is (0 on the way, 1 going in,
    /// 2 repairing).
    repair_since: u64 = 0,
    dock_stage: u8 = 0,
    /// Into a queue along a cubic Hermite curve (Cubic3DSplineSegment,
    /// OrientedQueueManager::SetSplineCoeff 0x539ae0): from where it was,
    /// along its heading, to its place in line, along the line; and how
    /// far along it is (0..1).
    spline: [4][3]f32 = @splat(.{ 0, 0, 0 }),
    spline_t: f32 = 0,
    /// Going through a wormhole (SetScaleEffect): this many times its
    /// length and 1/this its width and height; 1 otherwise.
    stretch: f32 = 1,
    /// Its model's animation (Entity::SetAnimationFlags, TriggerAnimation,
    /// EnableAnimation).
    anim: AnimPlay = .{},
    /// Taking crew from the team (the recrew command) until full.
    recrewing: bool = false,
    /// A computer player's ship heading home with too little crew.
    retreating: bool = false,
    /// Seconds its shields stay down while a boarding party it sent is
    /// in transit (the game's Disable effect, type 3).
    transport_shields_off: f32 = 0,
    /// Wormholes: the partner's entity id (0: none), the state of the
    /// mouth and seconds left in an opening or closing.
    wormhole_partner: u32 = 0,
    wormhole_state: enum(u8) { closed, opening, open, closing, collapsing } = .closed,
    wormhole_timer: f32 = 0,
    /// Wormholes: seconds since a ship last waited at it.
    wormhole_idle: f32 = 0,
    /// Wormholes: only this team's crafts may go through (Wormhole +0x19c,
    /// the scripts' SetWormholeTeam; -1: anyone).
    wormhole_team: i32 = -1,
    /// Wormholes: the station that keeps it up (Wormhole +0x1b4; 0: none).
    /// Once that is gone, it and its partner collapse.
    wormhole_station: u32 = 0,
    /// Wormholes: craft that go through are removed instead of coming out
    /// (SetWormholeDeleteOnTransport, Wormhole +0x1bc).
    wormhole_delete: bool = false,
    /// A computer player's scout fleeing to its nearest shipyard after
    /// being attacked (CraftProcess +0xec).
    scout_fleeing: bool = false,
    /// Scouting (CraftProcess +0xd0 / +0xcc): where it started, and how
    /// far from there it looks for unexplored cells (500 to begin with,
    /// 500 more each time none is left).
    scout_centre: ?[3]f32 = null,
    scout_radius: f32 = 0,
    /// Repair facilities: the ship in the dock (0: free).
    repair_dock: u32 = 0,
    /// Repair ships: seconds until they look for work again.
    repair_look: f32 = 0,
    attack_mode: AttackMode = .direct,
    /// The formation it moves in with others (CraftProcess::SetFormation
    /// 0x437840: each craft keeps its own): 0 loose, 1 column, 2 sheet,
    /// 3 cross, 4 x, 5 wall.
    formation: u8 = 0,
    /// Waypoint counter of the attack pattern.
    maneuver_step: u8 = 0,
    /// Formation group (index + 1; 0: none) and the speed it holds to
    /// (0: none).
    group: u16 = 0,
    /// Control group (Ctrl+0-9; Craft+0x120), shown by its selection.
    fleet: ?u8 = null,
    speed_cap: f32 = 0,
    /// Impulse speed set by a mission script (SetImpulseSpeed; 0: the
    /// ship's own): replaces its maximum, above it too (cutscenes).
    impulse_speed: f32 = 0,
    /// Moving on a mission script's order without warp (Goto with its
    /// warp flag clear: AI command 4, not 0x2b). A computer player's ship
    /// then keeps to impulse too, until its next move order.
    impulse_only: bool = false,
    /// Nebula effects on it this tick (`NebulaFx` bits).
    nebula: u8 = 0,
    /// The speed limit nebulae put on it this tick (-1: none); below its
    /// impulse speed it also keeps it from warping.
    nebula_speed_limit: f32 = -1,
    special_energy: f32 = 0,
    /// Seconds until each special weapon may be used again.
    special_cooldowns: [max_specials]f32 = @splat(0),
    /// Seconds a tractor/holding beam keeps it from moving.
    held: f32 = 0,
    /// A Ferengi scavenger's errand.
    salvage: ?Salvage = null,
    /// Set on a Ferengi cargo ship (zfercarg, TraderProcess).
    ferengi_trade: ?FerengiTrade = null,
    /// Trading stations: when the last Ferengi trader finished unloading
    /// (seconds of game time; TradingStation+0x2c4) and the trader on its
    /// way now (+0x2c8; 0: none).
    ferengi_visited: f32 = 0,
    ferengi_trader: u32 = 0,
    /// Speed boost: seconds left and factor.
    boost: f32 = 0,
    boost_factor: f32 = 1,
    cloaked: bool = false,
    /// Teams (bits) whose cloak detectors, or an ally's, reach this
    /// cloaked ship this tick (`World.updateVisibility`).
    detected: u16 = 0,
    /// Teams (bits) shown this ship for `granted_timer` seconds whatever
    /// their sensors (boarders: TimedGiveVision, 5 s).
    granted: u16 = 0,
    granted_timer: f32 = 0,
    /// Self destruct countdown (0 = none) and blast radius.
    destruct_timer: f32 = 0,
    destruct_radius: f32 = 0,
    /// Special weapon effects on this craft (SpecialObjectEffect), in
    /// seconds left: subsystems switched off (TimedDisable, by
    /// types.Subsystem), invincible, hyper (with its modifiers: fire,
    /// repair, turn, damage, speed, hit), taken over (and the team to go
    /// back to), rabid, crew disrupted, and sight shared with
    /// `sight_teams`.
    timed_off: [5]f32 = @splat(0),
    invincible: f32 = 0,
    hyper: f32 = 0,
    hyper_mods: [6]f32 = .{ 1, 1, 1, 1, 1, 1 },
    taken_over: f32 = 0,
    true_team: i32 = 0,
    rabid: f32 = 0,
    disrupted: f32 = 0,
    sight_timer: f32 = 0,
    sight_teams: u16 = 0,
    /// Toggle specials switched on (bit per special index), and the clock
    /// for their pulses.
    toggles: u8 = 0,
    toggle_clock: f32 = 0,
    /// Repulsion: a velocity on the map plane it drifts with (halving
    /// every second; an assumption on the game's damping).
    push: [2]f32 = .{ 0, 0 },
    /// An assimilated special weapon (Carrier::AddExtraWeapon): special
    /// `extra_index` of the class `extra_odf`, after the ship's own.
    extra_odf: []const u8 = "",
    extra_index: u8 = 0,
    /// The human player's interface is scrambled while this runs
    /// (TimedScrambleInterface on a craft of the user's team).
    ui_scrambled: f32 = 0,
    /// Set while a reflected hit is being dealt (no reflecting it back).
    reflect_depth: u8 = 0,
    /// TimedSensorScrambler: shots at it hit `scrambled` less often.
    scrambled: f32 = 0,
    scramble_timer: f32 = 0,
    /// TimedWeaponEnhancer: damage and range factors.
    enhance_damage: f32 = 1,
    enhance_range: f32 = 1,
    enhance_timer: f32 = 0,
    /// The particle art of the effect on it (`particleArt`) while
    /// `art_timer` runs.
    art: []const u8 = "",
    art_timer: f32 = 0,
    /// CloakEnhancer (craft +0x240): it may fire while cloaked for this
    /// long (Craft::FireAtRegular).
    cloak_fire: f32 = 0,
    /// TimedHoloEffect: shown to other teams as this class.
    disguise: []const u8 = "",
    disguise_timer: f32 = 0,
    /// SlowEffect: speed lost (fraction) while `slow_timer` runs.
    slow: f32 = 0,
    slow_timer: f32 = 0,
    /// A clone (ManheimEffect) or summoned craft: gone after this long
    /// (0: stays).
    expires: f32 = 0,
    /// Seconds left frozen by a temporal displacement (TimedPause:
    /// GameObject::SimulateAll skips its Simulate, so it neither moves,
    /// fires, repairs nor builds).
    paused: f32 = 0,
    /// A special weapon waiting to come into range (duty `special`).
    pending_special: ?PendingSpecial = null,

    alive: bool = true,
    /// Teams that see it (bit per team), recomputed every tick.
    seen: u16 = 0,
    /// As `seen`, before allies share what they see: the teams whose own
    /// units see it (the game's per-team visibility the mission scripts'
    /// IsVisibleToTeam reads).
    seen_own: u16 = 0,
    /// Tick it last took damage (0 = never), and who fired (0 = unknown):
    /// GameObject::UnderAttack and the fleets' DefendTheseShips.
    last_hit_tick: u64 = 0,
    last_attacker: u32 = 0,
    /// Research pods: the research station they are attached to
    /// (ResearchPod::AttachToResearchStation) and the pod hardpoint they
    /// sit on.
    research_station: u32 = 0,
    pod_slot: u8 = 0,
    /// Mission scripts: damage stops at 1 hull point (`CraftCannotDie`).
    cannot_die: bool = false,
    /// `ButItCanBeDerelicted`: a ship that cannot die still loses crew
    /// and systems to hits (and can become derelict). Without it, the
    /// game's Craft::DamageAlloc and CheckDerelict skip such a ship.
    derelictable: bool = false,
    /// `SetCanBeDecommissioned` (Craft +0x225, on by default).
    can_decommission: bool = true,
    /// GameObject +0x180: kept inside the map's bounds (less a 100-unit
    /// margin) as it moves. Set for objects that start inside the map;
    /// scripts switch it with `SetForceOntoMap`.
    force_onto_map: bool = false,
    /// `CraftCanRepair` (Craft +0x19c): systems mend themselves over time.
    can_self_repair: bool = true,
    /// `CraftCanRecrew`: may take crew from its team.
    can_recrew: bool = true,
    /// `SetAngularVelocity`'s turn about the vertical axis, radians a
    /// second (the game keeps a full vector; we turn the heading only).
    spin: f32 = 0,
    /// `SetName`: the craft's shown name (empty: its class's).
    name: []const u8 = "",
    /// A sprite node shown over the object (GameObject +0x3c, set by
    /// AddBillboardEffect / AddTransporterEffect, cleared by
    /// RemoveBillboardEffect); "" for none.
    billboard: []const u8 = "",
    /// `HideObject` (GameObject +0x26): not drawn.
    hidden: bool = false,
    /// `SetMaxShields`: shield capacity (0: the class's). Craft placed on
    /// a map have their maximum hull here until an upgrade or a new team
    /// (`World.classShields`).
    max_shields: f32 = 0,
    /// The object's own maximum hull (GameObject +0x160), saved with a
    /// map's craft; 0: the class's. Read it with `maxHull`.
    max_health: f32 = 0,
    /// Planets: the team that colonized it (-1: none) and its colonists.
    colonized_by: i32 = -1,
    population: f32 = 0,
    /// Planets: a shield has been built (Planet +0x2cc). Until then a
    /// planet has no shields.
    planet_shield: bool = false,
    /// Planets: the colony ship colonising it now (Planet +0x2b8,
    /// SetColonizer), 0 for none.
    colonizer: u32 = 0,
    /// Colony ships: colonists still to send on this order (Colony +0x254:
    /// the sparse level's population when ordered) and seconds to wait
    /// before the first pod (ColonyShipProcess +0x1b8).
    colony_budget: f32 = 0,
    colony_wait: f32 = 0,
    /// Colony ships: in range and circling the planet.
    colony_circling: bool = false,
    /// Borg colony ships: holding the pose that aims the beam at the
    /// planet (cBorgControl::BorgServoDirectionWithPitchOffset), so the
    /// pitch is the colonising order's, not the travel's.
    colony_aiming: bool = false,
    /// Orbital processing facilities: the planet they extract metal from
    /// this tick (0: none), for the beam.
    extracting: u32 = 0,
    /// Moons: the freighter mining it now (ResourceInterface +0xc,
    /// SetMiner), 0 for none.
    miner: u32 = 0,
    /// Freighters at a moon another freighter is mining: circling, waiting
    /// their turn.
    mine_waiting: bool = false,
    /// Pod colony ships landing on their planet (duty `land`): the gap to
    /// its surface when the landing began (ColonyShipProcess +0x1ac).
    land_from: f32 = 0,
    /// Entity being fired at (id), chosen automatically or ordered.
    attack: ?u32 = null,
    /// The attack target was ordered: chase it until it dies.
    attack_ordered: bool = false,
    /// Capturing (AiCommand 9, TRANSPORT_ATTACK; CraftProcess::
    /// TransportAttack 0x437e50): the ordered attack beams boarding
    /// parties at its target whenever it can, and attacks it otherwise.
    capture: bool = false,
    /// Warned about the dangerous nebula it is in (EnteringDangerousNebula).
    nebula_warned: bool = false,
    /// On priority repair: no other orders until the repair trip ends.
    priority_repair: bool = false,
    /// This tick the capture is beaming (no firing, no moving).
    beaming: bool = false,
    /// The id of the ship or station its transporter is sending crew to
    /// this tick, else 0. Craft::StartTransport (0x4c7a90) puts its
    /// race's transportSprite on both ends until StopTransport.
    transporting: u32 = 0,
    /// Teams (bits) boarding this ship right now: their ships hold their
    /// fire on it (Craft +0x100, set by Craft::StartTransport 0x4c7a90).
    /// Worked out every tick by `markBoarded`.
    boarded_by: u16 = 0,
    /// Seconds to the next boarding party of a capture.
    capture_timer: f32 = 0,
    /// Seconds until each weapon mount may fire again.
    cooldowns: [max_mounts]f32 = @splat(0),
    /// Build queue (front first) and seconds spent on the front item.
    queue: [max_queue]?*const ObjectType = @splat(null),
    build_progress: f32 = 0,
    /// The first queued item has been paid for and is building (a queued
    /// item is paid when it starts, Producer::StartBuild).
    build_paid: bool = false,
    /// The item whose missing resources were already announced, and which
    /// (bits of Shortfall.what): each is announced once per item.
    shortfall_item: ?*const ObjectType = null,
    shortfall_said: u8 = 0,
    /// Freighters: what they are doing, what they carry, where.
    mine_state: MineState = .off,
    cargo: f32 = 0,
    moon: ?u32 = null,
    dock: ?u32 = null,
    /// Minable objects: amount left by `types.Cargo`.
    left: [4]f32 = @splat(0),
    /// Subsystems a mission switched off (Disable*: the game's
    /// Craft::PermanentDisable*), whatever their health; bits by
    /// types.Subsystem.
    switched_off: u8 = 0,
    /// Teams that do not target it (AllowAsTarget(h, team, false)): bit per
    /// team.
    untargetable_by: u16 = 0,
    /// Marked for the mission's own use (SetSpecialForcesFlag).
    special_forces: bool = false,
    /// A computer player has looked at this craft once it was made
    /// (CraftProcess::Init: patrol scouts and strike forces).
    ai_rolled: bool = false,
    /// Cargo ships: what to load next (the trade menu), what is aboard
    /// and how much, where goods were loaded, the route's start (own) and
    /// goal stations, and where on the route the ship is.
    trade_next: TradeCargo = .goods,
    trade_loaded: TradeCargo = .goods,
    /// The goods a cargo ship carries: the trading station it loaded at
    /// and the index into that station's `cargoKey` list.
    goods_station: u32 = 0,
    goods_kind: u8 = 0,
    trade_amount: f32 = 0,
    trade_from: u32 = 0,
    trade_start: u32 = 0,
    trade_goal: u32 = 0,
    trade_leg: TradeLeg = .off,
    /// Freighters: what the cargo is.
    cargo_kind: types.Cargo = .dilithium,
    /// Stations: crew still to generate (`maxCrewGain`).
    crew_gain_left: f32 = 0,
    /// Fraction built; below 1 the object is under construction and inert.
    construction: f32 = 1,
    /// Construction ships: what they are building.
    job: ?Job = null,
    /// A planet base: the planet it circles.
    orbit: ?Orbit = null,
    /// Tick it was destroyed at (when not alive).
    destroyed_tick: u64 = 0,

    pub fn complete(self: *const Entity) bool {
        return self.construction >= 1;
    }

    pub fn specials(self: *const Entity) []const types.Special {
        const t = self.object_type orelse return &.{};
        return t.specials[0..@min(t.specials.len, max_specials)];
    }

    /// Whether `t` waits in the build queue.
    pub fn queues(self: *const Entity, t: *const types.ObjectType) bool {
        for (self.queue) |q| if (q == t) return true;
        return false;
    }

    pub fn queueLen(self: *const Entity) usize {
        for (self.queue, 0..) |q, i| if (q == null) return i;
        return max_queue;
    }

    pub fn weapons(self: *const Entity) []const types.Weapon {
        const t = self.object_type orelse return &.{};
        return t.weapons[0..@min(t.weapons.len, max_mounts)];
    }

    pub fn maxRange(self: *const Entity) f32 {
        var r: f32 = 0;
        for (self.weapons()) |w| r = @max(r, w.range);
        return r;
    }

    /// Can be shot at: alive and has health.
    pub fn targetable(self: *const Entity) bool {
        return self.alive and self.health > 0;
    }

    /// Subsystem `s` was knocked out and is not fully repaired yet, or a
    /// mission switched it off.
    pub fn disabled(self: *const Entity, s: types.Subsystem) bool {
        if (self.timed_off[@backingInt(s)] > 0) return true;
        return (self.offline | self.switched_off) & (@as(u8, 1) << @intCast(@backingInt(s))) != 0;
    }

    /// GameObject::GetMaxHealth: the object's own maximum hull.
    pub fn maxHull(self: *const Entity) f32 {
        if (self.max_health > 0) return self.max_health;
        return if (self.object_type) |t| t.max_health else 0;
    }

    /// Crewed type whose crew is gone.
    pub fn crewless(self: *const Entity) bool {
        const t = self.object_type orelse return false;
        return t.costs.crew > 0 and self.crew <= 0;
    }

    pub fn canMove(self: *const Entity) bool {
        return self.movement.canMove() and !self.disabled(.engines) and !self.crewless() and self.held <= 0;
    }

    pub fn canFire(self: *const Entity) bool {
        return self.paused <= 0 and self.disrupted <= 0 and (!self.cloaked or self.cloak_fire > 0) and !self.disabled(.weapons) and !self.crewless() and self.nebula & NebulaFx.weapons == 0;
    }

    /// Enemies can see (and so target) it.
    /// Current race: the one taken by capture, else the ODF's (may be "").
    pub fn race(self: *const Entity) []const u8 {
        if (self.race_override) |r| return r;
        return if (self.object_type) |t| t.race else "";
    }

    /// Whether `team` can make it out where it has sight: not cloaked,
    /// its own, or within reach of that team's cloak detectors.
    pub fn visibleTo(self: *const Entity, team: i32) bool {
        if (!self.cloaked or self.team == team) return true;
        if (team < 0 or team >= economy.max_teams) return false;
        return self.detected & (@as(u16, 1) << @intCast(team)) != 0;
    }

    /// Whether team `team`'s own units see it (allies not counted).
    pub fn seenByOwn(self: *const Entity, team: i32) bool {
        if (team < 0 or team >= economy.max_teams) return false;
        return self.seen_own & (@as(u16, 1) << @intCast(team)) != 0;
    }

    /// Whether team `team` sees it this tick (`World.updateVisibility`).
    pub fn seenBy(self: *const Entity, team: i32) bool {
        if (team < 0 or team >= economy.max_teams) return false;
        return self.seen & (@as(u16, 1) << @intCast(team)) != 0;
    }
};

/// A torpedo or other ordnance in flight.
pub const Shot = struct {
    shooter: u32,
    target: u32,
    position: [3]f32,
    speed: f32,
    /// Seconds left before it fizzles.
    life: f32,
    damage: f32,
    /// Decided when fired; misses fly past and expire.
    hits: bool,
    /// Index into the shooter's weapons, for visuals (255: a special).
    mount: u8,
    ordnance: types.Ordnance,
    /// Artillery: the point it flies to (where the target was).
    aim: ?[3]f32 = null,
    /// Its heading (unit). A hit keeps steering onto its target; a miss,
    /// or a shot whose target is gone, flies straight on until its
    /// lifeSpan runs out (Bullet::Simulate, Missile::Simulate).
    dir: [3]f32 = .{ 0, 0, 1 },
};

/// A shockwave explosion where an artillery shell landed
/// (ShockwaveExplosion::Simulate 0x467340).
pub const Shockwave = struct {
    at: [3]f32,
    age: f32 = 0,
    blast: types.Blast,
    /// Who fired it (blamed for the damage).
    owner: u32,
};

/// A colony pod on its way to a planet (ColonizerPod): it flies straight
/// down to the surface at `speed` and lands its colonists there
/// (Planet::LandColonists).
pub const Pod = struct {
    /// The colony ship that fired it.
    ship: u32 = 0,
    planet: u32,
    team: i32,
    colonists: f32,
    position: [3]f32,
    speed: f32,
    /// Visuals: model (`shotGeometry`) and trail (palette index, seconds).
    model: []const u8 = "",
    trail_colour: u8 = 0,
    trail_time: f32 = 0,
};

/// A Borg colonising beam at work (ColonizingBeam::Simulate 0x576b50):
/// while its ship still colonises the planet, it lands one colonist
/// every `per` seconds (transferTime / transferAmount) until it has
/// carried `remaining`; it shows for `life` seconds (its `lifeSpan`).
pub const ColonyBeam = struct {
    ship: u32,
    planet: u32,
    team: i32,
    /// The ship's special that fired it (for its hardpoints and sprite).
    special: u8,
    per: f32,
    accum: f32 = 0,
    remaining: f32,
    life: f32,
    /// Tick it was fired (for the sprite's animation and fade).
    tick: u64,
};

/// A recent instant hit (phaser beam), for visuals; not part of the state.
pub const Beam = struct {
    shooter: u32,
    target: u32,
    mount: u8,
    hits: bool,
    /// Tick the beam was fired, and how long it shows (seconds).
    tick: u64,
    duration: f32,
    /// Special weapon beams: the ordnance's sprite (empty: the mount's
    /// weapon decides).
    sprite: []const u8 = "",
    sprite_radius: f32 = 0,
};

/// A fresh, complete entity of type `t` with full shields, hull, systems
/// and crew.
pub fn makeEntity(t: *const ObjectType, team: i32, position: [3]f32, heading: f32, label: []const u8) Entity {
    return .{
        .id = 0,
        .odf = t.odf,
        .label = label,
        .team = team,
        .position = position,
        .heading = heading,
        .movement = t.movement,
        .object_type = t,
        .health = t.max_health,
        .shields = if (t.kind == .planet) 0 else t.max_health,
        .systems = t.subsystems,
        .crew = t.costs.crew,
        .special_energy = t.max_special_energy,
        .left = if (t.resource) |r| r.amounts else @splat(0),
        .crew_gain_left = t.crew_gain,
    };
}

/// Nebula effect bits (Entity.nebula).
pub const NebulaFx = struct {
    pub const weapons: u8 = 1;
    pub const shields: u8 = 2;
    pub const sensors: u8 = 4;
    pub const crew: u8 = 8;
    pub const hidden: u8 = 16;
    pub const metaphasic: u8 = 32;
    pub const cloak: u8 = 64;
};

/// Engines must be at this fraction of their hit points for warp
/// (mPreWarpCheck's 0.6).
pub const warp_engine_fraction: f32 = 0.6;

/// Developer switches for testing by hand (set only by a `-Ddebug`
/// build's chat commands; none of them is in the original). They are for
/// team 1, the player.
pub const Dev = struct {
    /// Team 1 and the others do not fire at each other unordered.
    peace: bool = false,
    /// Team 1 takes no damage.
    god: bool = false,
    /// Builds and station construction go `fast_factor` times faster.
    fast: bool = false,
    /// The tech tree allows everything.
    tech_all: bool = false,
    /// Team 1 sees everything (no fog of war).
    reveal: bool = false,

    pub const fast_factor: f32 = 20;

    pub fn speed(self: Dev) f32 {
        return if (self.fast) fast_factor else 1;
    }
};

/// RTS_CFG.h's damage coefficients (the executable's defaults when the
/// file lacks them).
/// The longest craft death sequence (Craft::InitialExplode 0x4c68e0: a
/// drifting craft or a hero, 5 s), in ticks.
pub const dying_max_ticks: u64 = 5 * tick_rate;

/// A team's research upgrades (Team +0x208..+0x218, set by
/// Team::SetUpgradeModifier 0x4987d0 from its upgrade pods; 1 = none).
pub const TeamUpgrades = struct {
    /// Shield generator level 2: shields absorb 1 - (1 - protection) / this.
    shield_div: f32 = 1,
    /// Shield generator level 3: maximum shields x this.
    max_shields: f32 = 1,
    /// Weapon control level 2: ordnance damage x this.
    damage: f32 = 1,
    /// Weapon control level 3: shot delay x this.
    shot_delay: f32 = 1,
    /// Engines (any level): combat and impulse speed x this.
    speed: f32 = 1,
    /// Life support from level 2: `lifeSupportLoss` x this.
    crew_loss: f32 = 1,
    /// Sensors from level 2: scan range x this.
    scan: f32 = 1,
};

pub const CombatCfg = struct {
    /// SHIELD_DAMAGE_PROTECTION: the part of a hit shields take unless
    /// the ODF says `shieldProtection`.
    shield_protection: f32 = 0.8,
    /// cfgFACING_CONSTANT and cfgFACING_WEIGHT: how much the side a hit
    /// comes from decides which system it lands on.
    facing_constant: f32 = 2,
    facing_weight: f32 = 0.8,
    /// cfgDOGFIGHT_RADIUS_MODIFIER and cfgCLOVERLEAF_RADIUS_MODIFIER: the
    /// circle and cloverleaf patterns' size by the target's radius (exe
    /// defaults).
    dogfight_radius_modifier: f32 = 10,
    cloverleaf_radius_modifier: f32 = 1.1,
    /// ANCHOR_PURSUIT_POINT_ANGLE: how far round the circle the ship
    /// aims ahead of its bearing (exe default pi / 4).
    anchor_pursuit_angle: f32 = 0.7853975,
};

/// cfgFLYBY_LENGTH_MODIFIER (an exe constant): how far past the target a
/// flyby runs, by the ship's range.
pub const flyby_length_modifier: f32 = 0.8;

pub const World = struct {
    /// Saved games (armada.serial) leave out what the map and the install
    /// give again when a mission loads, and the developer switches.
    pub const serial_skip = .{ "dying_hits", "table", "tech", "nav_grid", "dev", "pop_levels", "civilian_rate", "combat_cfg", "aips", "strategic", "scheduler", "hardpoint_at", "hardpoint_dir", "upgrades" };
    /// Research upgrades per team, worked out from the live upgrade pods
    /// at the start of every step (updateUpgrades).
    upgrades: [economy.max_teams]TeamUpgrades = @splat(.{}),

    /// Instant action: the AIP files computer players choose from, set by
    /// the host.
    aips: ?*const aip.Library = null,

    /// Where a model hardpoint of an object is in the world (Storm3D
    /// coordinates), when the host knows the models; research pods sit on
    /// their station's (ResearchStation::CreatePod 0x4ba570).
    hardpoint_at: ?*const fn (w: *const World, id: u32, name: []const u8) ?[3]f32 = null,
    /// A model hardpoint's forward axis in the world (unit), when the
    /// host knows the models.
    hardpoint_dir: ?*const fn (w: *const World, id: u32, name: []const u8) ?[3]f32 = null,

    dev: Dev = .{},
    /// RTS_CFG.h's population of each level (0 unpopulated, cfgPOP_SPARSE,
    /// _LIGHT, _MEDIUM, _HEAVY; Planet::GetPopFromLevel), set by the host.
    pop_levels: [5]f32 = @splat(0),
    /// RTS_CFG.h's `cfgPLANET_CIVILIAN_RATE_MODIFIER` (stock 0.2), set by
    /// the host.
    civilian_rate: f32 = 0.2,
    /// RTS_CFG.h's combat coefficients, set by the host.
    combat_cfg: CombatCfg = .{},

    gpa: Allocator,
    entities: std.ArrayList(Entity) = .empty,
    tick: u64 = 0,
    rng: std.Random.DefaultPrng,
    ferengi: Ferengi = .{},
    next_id: u32 = 1,
    shots: std.ArrayList(Shot) = .empty,
    shockwaves: std.ArrayList(Shockwave) = .empty,
    pods: std.ArrayList(Pod) = .empty,
    colony_beams: std.ArrayList(ColonyBeam) = .empty,
    /// Static obstacles and the pathfinding grid (built by `buildNav`).
    nav_grid: ?nav.Grid = null,
    /// Teams whose ships may route through wormholes (the mission
    /// script's EnableWormholeTravel, AI team +0xa).
    wormhole_travel: [economy.max_teams]bool = @splat(true),
    /// The stations the grid was built with (`stationSignature`).
    nav_station_sig: u64 = 0,
    /// Nebula entity ids (from `buildNav`).
    nebulae: std.ArrayList(u32) = .empty,
    /// Remaining waypoints after each moving entity's `target`, by id.
    paths: std.AutoArrayHashMapUnmanaged(u32, std.ArrayList([3]f32)) = .empty,
    /// Ships on a looping route (`Duty.route`; a script path of type 2,
    /// e.g. Patrol): the route's points.
    route_loops: std.AutoArrayHashMapUnmanaged(u32, std.ArrayList([3]f32)) = .empty,
    /// Hits during the last step (presentation; cleared each step).
    hits: std.ArrayList(Hit) = .empty,
    /// Builds that could not start this step for want of resources.
    shortfalls: std.ArrayList(Shortfall) = .empty,
    /// Where the damage being applied comes from (set around applyDamage
    /// by weapons; null for area effects).
    hit_from: ?[3]f32 = null,
    /// Who fired it (for the Admiral's Log's kills).
    hit_by: ?u32 = null,
    /// Statistics for the Admiral's Log.
    log: debrief.Log = .{},
    /// Where battles away from planets are said to happen (the map's
    /// name; BattleLandmark's default).
    battle_place: []const u8 = "",
    /// Resources a team's cargo ships delivered to other teams' trading
    /// stations: `traded[team][partner][cargo]` (Team::Register*Trade;
    /// dilithium, latinum, metal, crew).
    /// The map's bounds (BZN header), when known: min and max corners.
    bounds: ?[2][3]f32 = null,
    /// `AllowWarp` (g_allowWarp, read by cCraftControl::TryWarp).
    allow_warp: bool = true,
    /// GameSetup::isFog: off, every team sees everything.
    fog: bool = true,
    /// Instant action's Advanced options. Weapon Strength
    /// (GameSetup::GetDamageModifier, read by Craft::DamageAlloc): all
    /// damage to crafts is multiplied by it. Ship Build Time
    /// (GetBuildTimeModifier, GameObjectClass::Get_Build_Time): build
    /// times of SHIP and EVOLVE classes but the 8472 mothership. Global
    /// Build Cost (GetUnitCostModifier, Get_*_Cost): every cost, before
    /// it is truncated.
    damage_scale: f32 = 1,
    ship_build_scale: f32 = 1,
    unit_cost_scale: f32 = 1,
    /// Special Weapons Auto (isAutoSpecialWeapon): off, crafts keep their
    /// special weapon autonomy at none and it cannot be changed
    /// (CraftProcess::Init, SetSpecialWeaponAutonomy).
    auto_special: bool = true,
    /// Species' Mothership Movement (isAllowMothersMove): off, the 8472
    /// mothership takes no orders (CraftProcess::Handle_New_Command).
    mothers_move: bool = true,
    /// The tech level option (techlvl.odf techfile<N>); 4 is Free Tech,
    /// which the AI's build lists also look at.
    tech_level: u8 = 0,
    /// Cease fire (CeaseFireMonitor): until this game time (seconds) no
    /// craft fires and attack orders are dropped. `cease_fire_warned`
    /// and `cease_fire_over` are set when the one minute warning and the
    /// end are due (the frontend plays CeaseFireOneMinuteWarning and
    /// CeaseFireOver once each).
    cease_fire_until: f32 = 0,
    cease_fire_warned: bool = false,
    cease_fire_over: bool = true,
    /// The comm panel's giving (CommDisplay): Give Units
    /// (GameSetup::isAllowGive) lets allies hand each other crafts;
    /// Trade set to instant (isAllowInstantTrade) lets them hand each
    /// other resources.
    allow_give: bool = true,
    instant_trade: bool = false,
    /// Each team's race, as an index in `race_names` (`no_race` when the
    /// team has no player); what a team can be given depends on it.
    team_race: [economy.max_teams]u8 = @splat(no_race),
    /// Instant action's game type (GameTypeToTheDeath): a team is out
    /// once it has no craft left that is not derelict; when the teams
    /// still in are all allied, they win and the game is over.
    to_the_death: bool = false,
    /// Teams (bit n) with a craft that is not derelict, as of the last
    /// step (GameTypeGeneral +0x3c). Set while `to_the_death`.
    alive_teams: u16 = 0,
    /// The game is over (GameTypeGeneral +0x34) at `game_over_tick`;
    /// `victors` (bit n) are the teams that won (start location state 4).
    game_over: bool = false,
    game_over_tick: u64 = 0,
    victors: u16 = 0,
    /// Teams with unlimited resources (the Resources setting): their
    /// amounts stay at `unlimited_amounts`.
    unlimited: [economy.max_teams]bool = @splat(false),
    unlimited_amounts: Resources = .{},
    /// Script `PathPlanning` (USE_PATH_PLANNING, read by
    /// Path_Planner::Plan_A_Path): off, moves go straight to the goal.
    path_planning: bool = true,
    /// Script `CollisionPrevention` (g_preventionOn, read by
    /// Craft::Prevent_Collisions): off, ships do not push each other apart.
    collision_prevention: bool = true,
    /// Path planning and warp-suppression values (RTS_CFG), used when the
    /// grid is built.
    path_cfg: nav.PathConfig = .{},
    /// Station placement grid settings (RTS_CFG).
    placement_cfg: placement.Config = .{},
    /// Team::RecordStationAttackOrderByTeam: `[owner][by]` counts attack
    /// orders `by` gave against `owner`'s stations while allied, at most
    /// one per 0.05 s (`GetAllyStationAttacks`).
    station_attacks: [economy.max_teams][economy.max_teams]u32 = @splat(@splat(0)),
    station_attack_time: [economy.max_teams][economy.max_teams]f32 = @splat(@splat(-1)),
    traded: [economy.max_teams][economy.max_teams][4]f32 = @splat(@splat(@splat(0))),
    /// Ion storms in space (special weapon).
    storms: std.ArrayList(Storm) = .empty,
    /// Black holes from black hole generators.
    black_holes: std.ArrayList(BlackHoleFx) = .empty,
    /// Temporal displacements (visuals).
    temporals: std.ArrayList(TemporalFx) = .empty,
    /// Drains from special weapons.
    drains: std.ArrayList(Drain) = .empty,
    /// Mines laid by mine layers.
    mines: std.ArrayList(Mine) = .empty,
    /// Effect ordnance on its way (torpedoes and missiles).
    special_shots: std.ArrayList(SpecialShot) = .empty,
    /// Ships that went through a wormhole during the last step
    /// (presentation; cleared each step): ship, entry, exit.
    transits: std.ArrayList(struct { ship: u32, entry: u32, exit: u32 }) = .empty,
    /// Crafts hit during the last step while dying (their death sequence
    /// runs 0.5 s shorter for each: Craft::DestroyShip 0x4c96f0).
    dying_hits: std.ArrayList(u32) = .empty,
    /// Groups moving in formation (index + 1 is Entity.group).
    groups: std.ArrayList(FormationGroup) = .empty,
    /// Weapons fired during the last step (sound only; not state).
    fired: std.ArrayList(struct { shooter: u32, mount: u8 }) = .empty,
    /// Transporter parties sent during the last step, sender and target
    /// ids (sound only; not state).
    parties: std.ArrayList(struct { from: u32, to: u32 }) = .empty,
    /// Derelicts a Ferengi scavenger took hold of during the last step
    /// (presentation: the owner hears ComputerVoice's FerengiArrives).
    towed: std.ArrayList(u32) = .empty,
    /// Construction events of the last step (presentation only; not state).
    building: std.ArrayList(BuildEvent) = .empty,
    /// What the computer voice said since the host last drained it
    /// (presentation; the host clears it after playing).
    announcements: std.ArrayList(Announcement) = .empty,
    /// Beams fired in the last few seconds (visual only).
    beams: std.ArrayList(Beam) = .empty,
    /// Entities destroyed so far, in order (visual/event use).
    destroyed: std.ArrayList(u32) = .empty,
    /// Resources per team (index = team; 0 is neutral).
    teams: [economy.max_teams]Resources = @splat(.{}),
    /// Diplomacy: `allied[a][b]` never fight. Teams that are not `active`
    /// (no player slot in the map: scripted extras such as a friendly
    /// starbase) are left alone and do not start fights. Default: every
    /// team is active and only allied with itself.
    allied: [economy.max_teams][economy.max_teams]bool = blk: {
        var a: [economy.max_teams][economy.max_teams]bool = @splat(@splat(false));
        for (0..economy.max_teams) |i| a[i][i] = true;
        break :blk a;
    },
    active: [economy.max_teams]bool = @splat(true),
    /// `neutral[a][b]`: a leaves b alone without being allied (mission
    /// scripts' `SetRelation(a, b, neutral)`).
    neutral: [economy.max_teams][economy.max_teams]bool = @splat(@splat(false)),
    /// Computer players paused (mission scripts, during cutscenes), all
    /// at once or per team (EnableTeam wakes one).
    ai_paused: bool = false,
    /// The difficulty setting's effect on the user (team 1) in single
    /// player: damage taken (Craft::DamageAlloc, EASY_DAMAGE /
    /// HARD_DAMAGE) and mining rate (MiningBeam::MineResources,
    /// EASY_MINING_MODIFIER / HARD_MINING_MODIFIER). 1 at medium.
    user_damage: f32 = 1,
    user_mining: f32 = 1,
    ai_team_paused: [economy.max_teams]bool = @splat(false),
    /// Crew generated per second per crew-generating station, by team
    /// (the race ODF's `crewAccumulationRate`).
    crew_rate: [economy.max_teams]f32 = @splat(economy.default_crew_rate),
    /// Each team's race crew rules (status, boarding, retreat).
    race_crew: [economy.max_teams]economy.RaceCrew = @splat(.{}),
    /// Boarding parties on their way (they land after
    /// `transporter_action_delay`).
    boarding: std.ArrayList(BoardingParty) = .empty,
    /// Crew capacity without any stations (RTS_CFG STARTING_CREW_CAPACITY).
    base_crew_capacity: f32 = economy.default_crew_capacity,
    /// Officers: the team's limit before stations (starting resources),
    /// and, each tick, those in use and the limit with stations
    /// (`updateOfficers`). The game shows "in use/limit".
    officer_base: [economy.max_teams]f32 = @splat(economy.default_starting.officers),
    officers_used: [economy.max_teams]f32 = @splat(0),
    officer_limit: [economy.max_teams]f32 = @splat(economy.default_starting.officers),
    /// Computer players (index = team).
    ai: [economy.max_teams]?ai.State = @splat(null),
    /// The computer players' strategic maps (strategic.zig), made at their
    /// first update; not saved: rebuilt after a load (the death map starts
    /// over).
    strategic: [economy.max_teams]?*strategic.Map = @splat(null),
    /// The computer players' goals and scheduler (aigoals.zig); not saved
    /// either: rebuilt after a load.
    scheduler: [economy.max_teams]?*aigoals.Scheduler = @splat(null),
    /// The AI handicaps (instant action's AI Resource Cost and AI Build
    /// Time sliders): a team's costs and build times are multiplied by
    /// these.
    cost_factor: [economy.max_teams]f32 = @splat(1),
    build_factor: [economy.max_teams]f32 = @splat(1),
    /// When each computer player last attacked with everything
    /// (AI::TeamAttackAll), in ticks.
    gang_tick: [economy.max_teams]u64 = @splat(0),
    /// Object types, for AI build decisions.
    table: ?*types.Table = null,
    /// Build requirements; null = everything buildable.
    tech: ?*const tt.TechTree = null,
    /// Entities spawned by builders this tick, added after the update loop.
    spawned: std.ArrayList(Entity) = .empty,
    built_count: u32 = 0,

    pub fn init(gpa: Allocator, seed: u64) World {
        return .{ .gpa = gpa, .rng = .init(seed) };
    }

    pub fn deinit(self: *World) void {
        for (&self.scheduler) |*m| if (m.*) |x| {
            x.deinit();
            self.gpa.destroy(x);
            m.* = null;
        };
        for (&self.strategic) |*m| if (m.*) |x| {
            x.deinit();
            self.gpa.destroy(x);
            m.* = null;
        };
        for (self.route_loops.values()) |*l| l.deinit(self.gpa);
        self.route_loops.deinit(self.gpa);
        self.entities.deinit(self.gpa);
        self.log.deinit(self.gpa);
        self.shots.deinit(self.gpa);
        self.shockwaves.deinit(self.gpa);
        self.pods.deinit(self.gpa);
        self.colony_beams.deinit(self.gpa);
        self.beams.deinit(self.gpa);
        self.fired.deinit(self.gpa);
        self.parties.deinit(self.gpa);
        self.towed.deinit(self.gpa);
        self.building.deinit(self.gpa);
        self.announcements.deinit(self.gpa);
        self.groups.deinit(self.gpa);
        self.boarding.deinit(self.gpa);
        self.transits.deinit(self.gpa);
        self.dying_hits.deinit(self.gpa);
        self.storms.deinit(self.gpa);
        self.black_holes.deinit(self.gpa);
        self.temporals.deinit(self.gpa);
        self.drains.deinit(self.gpa);
        self.mines.deinit(self.gpa);
        self.special_shots.deinit(self.gpa);
        self.hits.deinit(self.gpa);
        self.shortfalls.deinit(self.gpa);
        self.destroyed.deinit(self.gpa);
        self.spawned.deinit(self.gpa);
        self.nebulae.deinit(self.gpa);
        for (self.paths.values()) |*p| p.deinit(self.gpa);
        self.paths.deinit(self.gpa);
        if (self.nav_grid) |*g| g.deinit();
    }

    pub fn spawn(self: *World, e: Entity) !u32 {
        var copy = e;
        copy.id = self.next_id;
        // GameObject::Init: objects made inside the map are kept on it.
        if (self.bounds) |b| copy.force_onto_map = copy.position[0] >= b[0][0] and copy.position[0] <= b[1][0] and copy.position[2] >= b[0][2] and copy.position[2] <= b[1][2];
        self.next_id += 1;
        if (!self.auto_special) copy.special_autonomy = .none else if (self.isComputer(e.team)) copy.special_autonomy = .high;
        // GameObject::InitializeGeometry: the class's `animation`.
        if (copy.object_type) |t| copy.anim = .{ .mode = switch (t.animation) {
            1 => .once,
            2 => .loop,
            else => .first,
        } };
        try self.entities.append(self.gpa, copy);
        if (craftRecord(&copy, self.tick)) |r| self.log.created(self.gpa, r);
        return copy.id;
    }

    /// Ids are assigned in spawn order and entities are never removed, so
    /// id n is entity n-1.
    pub fn getConst(self: *const World, id: u32) ?*const Entity {
        if (id == 0 or id > self.entities.items.len) return null;
        return &self.entities.items[id - 1];
    }

    pub fn get(self: *World, id: u32) ?*Entity {
        if (id == 0 or id > self.entities.items.len) return null;
        return &self.entities.items[id - 1];
    }

    pub const ConstructError = error{ NotAConstructor, NotBuildable, CannotAfford, Busy, Locked };

    pub const BuildError = error{ NotABuilder, NotBuildable, QueueFull, CannotAfford, Locked };

    /// Advances one tick. Entities update in id order.
    pub fn step(self: *World) void {
        // Stations stamp the path planner (CraftClass::AddToPathPlanners
        // when one is placed): rebuild it when the set of stations changes.
        if (self.nav_grid != null) {
            const sig = self.stationSignature();
            if (sig != self.nav_station_sig) {
                self.nav_station_sig = sig;
                self.buildNav() catch {};
            }
        }
        self.fired.clearRetainingCapacity();
        self.parties.clearRetainingCapacity();
        self.towed.clearRetainingCapacity();
        self.building.clearRetainingCapacity();
        // The host drains announcements (some come from orders between
        // steps); without one, keep them from piling up.
        if (self.announcements.items.len > 1024) self.announcements.clearRetainingCapacity();
        self.transits.clearRetainingCapacity();
        self.dying_hits.clearRetainingCapacity();
        self.hits.clearRetainingCapacity();
        self.shortfalls.clearRetainingCapacity();
        self.updateGroups();
        self.updateWormholes();
        self.updateUpgrades();
        self.updateStorms();
        self.updateBlackHoleFx();
        self.updateTemporals();
        self.updateDrains();
        self.updateMines();
        self.updateSpecialShots();
        self.updatePendingSpecials();
        self.updateFerengi();
        self.updateBoarding();
        for (self.entities.items) |*e| {
            if (!e.alive) continue;
            e.transporting = 0;
            if (e.paused > 0) {
                e.paused -= dt;
                e.speed = 0;
                continue;
            }
            // Still leaving the building that made it.
            if (e.exit_from != 0) {
                self.updateExit(e);
                continue;
            }
            // ResearchPod::Simulate: a pod whose station is gone goes too.
            if (e.research_station != 0) {
                const st = self.getConst(e.research_station);
                if (st == null or !st.?.alive) {
                    self.destroy(e);
                    continue;
                }
            }
            self.updateDuty(e);
            if (!e.alive) continue;
            if (e.priority_repair and e.duty != .repair) e.priority_repair = false;
            self.updateRecrew(e);
            self.updateRetreat(e);
            self.updateRepairWork(e);
            self.updateTrade(e);
            self.updateSalvage(e);
            self.updateFerengiTrade(e);
            self.updateTarget(e);
            self.chase(e);
            self.updateCapture(e);
            self.pursue(e);
            self.autoSpecials(e);
            self.updateEffects(e);
            self.updateNebula(e);
            self.updateSystems(e);
            self.checkDerelict(e);
            self.updateMining(e);
            self.updateConstruction(e);
            self.updateYardAnim(e);
            self.followPath(e);
            updatePitch(e);
            if (e.canMove() and !evolving(e)) {
                const impulse = self.impulseOf(e);
                var speed = if (e.warping) e.movement.warp_speed else impulse * (if (e.boost > 0) e.boost_factor else 1);
                if (e.speed_cap > 0 and !e.warping) speed = @min(speed, e.speed_cap);
                if (e.nebula_speed_limit >= 0) speed = @min(speed, e.nebula_speed_limit);
                if (e.hyper > 0 and !e.warping) speed *= e.hyper_mods[4];
                if (e.slow_timer > 0) speed *= 1 - std.math.clamp(e.slow, 0, 0.5);
                moveEntity(e, speed);
            } else e.speed = 0;
            self.keepOnMap(e);
            if (e.spin != 0) e.heading += e.spin * dt;
            if (e.complete()) self.updateBuild(e);
            // Idle ships take up their post where they stand.
            if (e.goal == null) e.self_goal = false;
            if (e.goal == null and e.attack == null and e.duty == .none) e.post = e.position;
        }
        self.separate();
        self.updateVisibility();
        self.updateCrew();
        self.updateOfficers();
        // Computer players think in turn, staggered across ticks.
        if (!self.ai_paused) for (self.ai, 0..) |a, t| if (a != null and !self.ai_team_paused[t] and (self.tick + t * 3) % ai.think_ticks == 0) ai.think(self, @intCast(t));
        self.aiRecycleResources();
        self.updateOrbits();
        self.updateOrbitals();
        self.updateBlackHoles();
        for (self.spawned.items) |n| {
            const id = self.spawn(n) catch continue;
            const ne = self.get(id).?;
            if (ne.goal) |g| {
                ne.goal = null;
                self.setGoal(ne, g);
            }
        }
        self.spawned.clearRetainingCapacity();
        self.updateCeaseFire();
        self.markBoarded();
        for (self.entities.items) |*e| {
            if (e.alive and e.complete() and e.canFire() and !e.beaming and e.exit_from == 0) {
                if (!self.cease_fire_over) e.attack = null;
                self.fireWeapons(e);
            }
        }
        self.updateShots();
        self.updatePods();
        self.updateColonyBeams();
        self.updatePlanets();
        self.keepUnlimited();
        self.snapshotStrength();
        if (self.to_the_death and !self.game_over) self.checkToTheDeath();
        self.tick += 1;
        // Drop beams older than 5 s.
        var i: usize = 0;
        while (i < self.beams.items.len) {
            if (self.tick - self.beams.items[i].tick > 5 * tick_rate) _ = self.beams.orderedRemove(i) else i += 1;
        }
    }

    /// Distance on the ground plane. Height is ignored for gameplay: play
    /// happens on the grid, and some objects sit well above or below it
    /// (dilithium moons are 400-600 units below, `distanceBelowGrid`).
    pub fn distance(a: [3]f32, b: [3]f32) f32 {
        const dx = a[0] - b[0];
        const dz = a[2] - b[2];
        return @sqrt(dx * dx + dz * dz);
    }

    /// Seconds a colony ship waits, facing the planet, before its first
    /// pod (ColonyShipProcess +0x1b8).
    pub const colony_aim_wait = 2;

    /// How much closer to the planet's centre a landing colony ship gets
    /// a second at full scale (ColonyShipProcess::Do_Timestep: 5 x scale
    /// x dt off the circling radius).
    pub const land_descent: f32 = 5;

    /// A repair facility's dock (Shipyard::InitializeGeometry 0x4bb2c0,
    /// OrientedQueueManager 0x538f60): the `repairHardpoint` and its way
    /// in (the node's +z; without the node a point 1.5 radii out in front,
    /// facing the facility's way), and the entry point: the repair point
    /// stepped back 25 at a time until it is outside the facility.
    pub const RepairDock = struct { at: [3]f32, dir: [3]f32, entry: [3]f32 };

    pub fn radiusOf(e: *const Entity) f32 {
        return if (e.object_type) |t| t.radius else 0;
    }

    /// BattleLandmark::GetClosestBattleLandmark: the nearest planet's name,
    /// else the map's.
    pub const Landmark = struct { id: u32, place: []const u8 };

    pub const SourceCtx = struct { miner: types.Miner, kind: types.Cargo };

    pub const DockCtx = struct { team: i32, kind: types.Cargo };

    pub const SpecialError = error{ NoSuchSpecial, Unsupported, NotReady, NoEnergy, NeedsTarget, OutOfRange };

    pub const Exchange = enum { dilithium, metal };
    /// What a buy, sell or recycle came to: done, short of what it costs
    /// (the computer voice's Insufficient*ToBuy), or not possible.
    pub const ExchangeResult = enum { done, short_latinum, short_dilithium, short_metal, refused };
    /// Economy::GetDilithiumExchangeRate / GetMetalExchangeRate (0x4760a0):
    /// 0.7 for every team.
    pub const exchange_rate: f32 = 0.7;
    pub const exchange_amount: f32 = 100;

    pub fn dist3(a: [3]f32, b: [3]f32) f32 {
        const dx = a[0] - b[0];
        const dy = a[1] - b[1];
        const dz = a[2] - b[2];
        return @sqrt(dx * dx + dy * dy + dz * dz);
    }

    /// FNV-1a over the simulation state, in id order.
    pub fn hash(self: *const World) u64 {
        var h = std.hash.Fnv1a_64.init();
        h.update(std.mem.asBytes(&self.tick));
        for (self.entities.items) |e| {
            h.update(std.mem.asBytes(&e.id));
            h.update(std.mem.asBytes(&e.position));
            h.update(std.mem.asBytes(&e.heading));
            h.update(std.mem.asBytes(&e.speed));
            h.update(std.mem.asBytes(&e.health));
            h.update(std.mem.asBytes(&e.shields));
            h.update(std.mem.asBytes(&e.systems));
            h.update(std.mem.asBytes(&e.crew));
            h.update(&.{ e.offline, e.nebula });
            h.update(std.mem.asBytes(&e.special_energy));
            h.update(std.mem.asBytes(&e.special_cooldowns));
            h.update(std.mem.asBytes(&e.held));
            h.update(std.mem.asBytes(&e.boost));
            h.update(std.mem.asBytes(&e.destruct_timer));
            h.update(&.{@intFromBool(e.cloaked)});
            h.update(std.mem.asBytes(&e.detected));
            h.update(std.mem.asBytes(&e.crew_gain_left));
            h.update(&.{@backingInt(e.cargo_kind)});
            h.update(&.{ @intFromBool(e.target != null), @intFromBool(e.alive), @intFromBool(e.warping) });
            const attack: u32 = e.attack orelse 0;
            h.update(std.mem.asBytes(&attack));
            h.update(std.mem.asBytes(&e.cooldowns));
            h.update(std.mem.asBytes(&e.build_progress));
            h.update(&.{ @backingInt(e.mine_state), @intCast(e.queueLen()) });
            h.update(std.mem.asBytes(&e.cargo));
            h.update(std.mem.asBytes(&e.left));
            h.update(std.mem.asBytes(&e.construction));
            if (e.job) |j| {
                h.update(std.mem.asBytes(&j.site));
                const station: u32 = j.station orelse 0;
                h.update(std.mem.asBytes(&station));
            }
        }
        h.update(std.mem.asBytes(&self.teams));
        for (self.shots.items) |s| {
            h.update(std.mem.asBytes(&s.target));
            h.update(std.mem.asBytes(&s.position));
            h.update(std.mem.asBytes(&s.life));
        }
        return h.final();
    }

    // ---------------------------------------------------------- by topic
    // The methods of each topic live in its own file (sim/<topic>.zig).
    // movement.zig
    pub const stationSignature = movement_mod.stationSignature;
    pub const buildNav = movement_mod.buildNav;
    pub const setGoal = movement_mod.setGoal;
    pub const clearGoal = movement_mod.clearGoal;
    pub const followPath = movement_mod.followPath;
    pub const placementGrid = movement_mod.placementGrid;
    pub const canPlace = movement_mod.canPlace;
    pub const warpSuppressed = movement_mod.warpSuppressed;
    pub const mayWarp = movement_mod.mayWarp;
    pub const impulseOf = movement_mod.impulseOf;
    pub const separate = movement_mod.separate;
    pub const arriveIfCrowded = movement_mod.arriveIfCrowded;
    pub const separable = movement_mod.separable;
    pub const shipRadius = movement_mod.shipRadius;
    pub const turnToward = movement_mod.turnToward;
    pub const randomMapPoint = movement_mod.randomMapPoint;
    pub const keepOnMap = movement_mod.keepOnMap;
    // teams.zig
    pub const setStartingResources = teams_mod.setStartingResources;
    pub const updateOfficers = teams_mod.updateOfficers;
    pub const teamResources = teams_mod.teamResources;
    pub const mayGive = teams_mod.mayGive;
    pub const raceUses = teams_mod.raceUses;
    pub const giveResource = teams_mod.giveResource;
    pub const giveUnits = teams_mod.giveUnits;
    pub const costOfPub = teams_mod.costOfPub;
    pub const teamCost = teams_mod.teamCost;
    pub const buildRate = teams_mod.buildRate;
    pub const costOf = teams_mod.costOf;
    pub const hostile = teams_mod.hostile;
    pub const setDiplomacy = teams_mod.setDiplomacy;
    pub const setAlliances = teams_mod.setAlliances;
    pub const updateCeaseFire = teams_mod.updateCeaseFire;
    pub const ceaseFire = teams_mod.ceaseFire;
    pub const checkToTheDeath = teams_mod.checkToTheDeath;
    // orders.zig
    pub const orderWarp = orders_mod.orderWarp;
    pub const orderRoute = orders_mod.orderRoute;
    pub const orderRouteLoop = orders_mod.orderRouteLoop;
    pub const resumeRouteLoop = orders_mod.resumeRouteLoop;
    pub const followRoute = orders_mod.followRoute;
    pub const order = orders_mod.order;
    pub const orderMove = orders_mod.orderMove;
    pub const planetBaseSite = orders_mod.planetBaseSite;
    pub const updateOrbits = orders_mod.updateOrbits;
    pub const addToLog = orders_mod.addToLog;
    pub const removeFromLog = orders_mod.removeFromLog;
    pub const orderConstruct = orders_mod.orderConstruct;
    pub const dropJob = orders_mod.dropJob;
    pub const orderMine = orders_mod.orderMine;
    pub const orderLocked = orders_mod.orderLocked;
    pub const setAlert = orders_mod.setAlert;
    pub const setMoveAutonomy = orders_mod.setMoveAutonomy;
    pub const setSpecialAutonomy = orders_mod.setSpecialAutonomy;
    pub const isComputer = orders_mod.isComputer;
    pub const setComputer = orders_mod.setComputer;
    pub const startDuty = orders_mod.startDuty;
    pub const orderGuard = orders_mod.orderGuard;
    pub const orderPatrol = orders_mod.orderPatrol;
    pub const orderScout = orders_mod.orderScout;
    pub const orderHunt = orders_mod.orderHunt;
    pub const setRally = orders_mod.setRally;
    pub const updateDuty = orders_mod.updateDuty;
    // production.zig
    pub const techAllows = production_mod.techAllows;
    pub const techNeed = production_mod.techNeed;
    pub const techPossible = production_mod.techPossible;
    pub const techNeeds = production_mod.techNeeds;
    pub const techNeedsOf = production_mod.techNeedsOf;
    pub const teamHas = production_mod.teamHas;
    pub const possibleIn = production_mod.possibleIn;
    pub const stem = production_mod.stem;
    pub const queueBuild = production_mod.queueBuild;
    pub const podResearched = production_mod.podResearched;
    pub const buildsInPlace = production_mod.buildsInPlace;
    pub const evolving = production_mod.evolving;
    pub const evolvesAtSite = production_mod.evolvesAtSite;
    pub const builderTeam = production_mod.builderTeam;
    pub const shieldBuildable = production_mod.shieldBuildable;
    pub const cancelBuild = production_mod.cancelBuild;
    pub const cancelBuildAt = production_mod.cancelBuildAt;
    pub const stop = production_mod.stop;
    pub const updateBuild = production_mod.updateBuild;
    pub const startExit = production_mod.startExit;
    pub const queueSpeed = production_mod.queueSpeed;
    pub const updateExit = production_mod.updateExit;
    pub const say = production_mod.say;
    pub const sayAt = production_mod.sayAt;
    pub const tryPay = production_mod.tryPay;
    pub const finishEvolve = production_mod.finishEvolve;
    pub const landmarkOf = production_mod.landmarkOf;
    pub const snapshotStrength = production_mod.snapshotStrength;
    pub const logSpent = production_mod.logSpent;
    pub const updateConstruction = production_mod.updateConstruction;
    pub const freeFreighter = production_mod.freeFreighter;
    pub const updateUpgrades = production_mod.updateUpgrades;
    pub const teamUpgrades = production_mod.teamUpgrades;
    pub const classShields = production_mod.classShields;
    pub const maxShields = production_mod.maxShields;
    pub const scanRange = production_mod.scanRange;
    // combat.zig
    pub const mayAttack = combat_mod.mayAttack;
    pub const orderAttack = combat_mod.orderAttack;
    pub const attackCaptures = combat_mod.attackCaptures;
    pub const orderCapture = combat_mod.orderCapture;
    pub const updateCapture = combat_mod.updateCapture;
    pub const markBoarded = combat_mod.markBoarded;
    pub const recordStationAttack = combat_mod.recordStationAttack;
    pub const damageSystem = combat_mod.damageSystem;
    pub const Reach = combat_mod.Reach;
    pub const teamSees = combat_mod.teamSees;
    pub const mayFireAt = combat_mod.mayFireAt;
    pub const bestTarget = combat_mod.bestTarget;
    pub const targetScore = combat_mod.targetScore;
    pub const updateTarget = combat_mod.updateTarget;
    pub const edgeDistance = combat_mod.edgeDistance;
    pub const targetReach = combat_mod.targetReach;
    pub const pursue = combat_mod.pursue;
    pub const specialAvailable = combat_mod.specialAvailable;
    pub const autoSpecials = combat_mod.autoSpecials;
    pub const updateRetreat = combat_mod.updateRetreat;
    pub const attackLocation = combat_mod.attackLocation;
    pub const tooFar = combat_mod.tooFar;
    pub const chase = combat_mod.chase;
    pub const maneuver = combat_mod.maneuver;
    pub const circlePoint = combat_mod.circlePoint;
    pub const clampToMap = combat_mod.clampToMap;
    pub const setAttackMode = combat_mod.setAttackMode;
    pub const fireWeapons = combat_mod.fireWeapons;
    pub const hitChance = combat_mod.hitChance;
    pub const muzzleOf = combat_mod.muzzleOf;
    pub const shotHeading = combat_mod.shotHeading;
    pub const speedFraction = combat_mod.speedFraction;
    pub const fire = combat_mod.fire;
    pub const selfDestruct = combat_mod.selfDestruct;
    pub const applyDamage = combat_mod.applyDamage;
    pub const shieldAbsorption = combat_mod.shieldAbsorption;
    pub const damageLocation = combat_mod.damageLocation;
    pub const hitChances = combat_mod.hitChances;
    pub const killCrew = combat_mod.killCrew;
    pub const destroy = combat_mod.destroy;
    pub const updateShots = combat_mod.updateShots;
    pub const updateShockwaves = combat_mod.updateShockwaves;
    // specials.zig
    pub const useSpecial = specials_mod.useSpecial;
    pub const useSpecialAt = specials_mod.useSpecialAt;
    pub const applyEffect = specials_mod.applyEffect;
    pub const timedDisable = specials_mod.timedDisable;
    pub const updateEffects = specials_mod.updateEffects;
    pub const updateDrains = specials_mod.updateDrains;
    pub const applySelfEffect = specials_mod.applySelfEffect;
    pub const specialsOf = specials_mod.specialsOf;
    pub const shieldFraction = specials_mod.shieldFraction;
    pub const aiEffectUse = specials_mod.aiEffectUse;
    pub const launchEffect = specials_mod.launchEffect;
    pub const updateSpecialShots = specials_mod.updateSpecialShots;
    pub const reflectOf = specials_mod.reflectOf;
    pub const updateToggles = specials_mod.updateToggles;
    pub const updateMines = specials_mod.updateMines;
    pub const alliedTeams = specials_mod.alliedTeams;
    pub const updateTemporals = specials_mod.updateTemporals;
    pub const commandSpecial = specials_mod.commandSpecial;
    pub const updatePendingSpecials = specials_mod.updatePendingSpecials;
    pub const endPendingSpecial = specials_mod.endPendingSpecial;
    pub const updateBlackHoleFx = specials_mod.updateBlackHoleFx;
    // groups.zig
    pub const orderFormationAttack = groups_mod.orderFormationAttack;
    pub const heldInFormation = groups_mod.heldInFormation;
    pub const orderFormation = groups_mod.orderFormation;
    pub const orderWarpOr = groups_mod.orderWarpOr;
    pub const leaveGroup = groups_mod.leaveGroup;
    pub const endGroup = groups_mod.endGroup;
    pub const slotPoint = groups_mod.slotPoint;
    pub const updateGroups = groups_mod.updateGroups;
    // colonize.zig
    pub const maxPopulation = colonize_mod.maxPopulation;
    pub const colonizeSpecial = colonize_mod.colonizeSpecial;
    pub const canColonize = colonize_mod.canColonize;
    pub const activeColonizer = colonize_mod.activeColonizer;
    pub const orderColonize = colonize_mod.orderColonize;
    pub const endColonize = colonize_mod.endColonize;
    pub const updateColonize = colonize_mod.updateColonize;
    pub const colonizeRange = colonize_mod.colonizeRange;
    pub const isColonyBeam = colonize_mod.isColonyBeam;
    pub const finishColonize = colonize_mod.finishColonize;
    pub const updateLanding = colonize_mod.updateLanding;
    pub const updatePlanets = colonize_mod.updatePlanets;
    pub const podsInFlight = colonize_mod.podsInFlight;
    pub const updatePods = colonize_mod.updatePods;
    pub const updateColonyBeams = colonize_mod.updateColonyBeams;
    pub const landingScale = colonize_mod.landingScale;
    pub const landColonists = colonize_mod.landColonists;
    // crew.zig
    pub const orderDecommission = crew_mod.orderDecommission;
    pub const orderTransport = crew_mod.orderTransport;
    pub const stopTransport = crew_mod.stopTransport;
    pub const recrew = crew_mod.recrew;
    pub const stopRecrew = crew_mod.stopRecrew;
    pub const updateRecrew = crew_mod.updateRecrew;
    pub const crewStatus = crew_mod.crewStatus;
    pub const crewMultiplier = crew_mod.crewMultiplier;
    pub const ownerTeam = crew_mod.ownerTeam;
    pub const canBeamTo = crew_mod.canBeamTo;
    pub const beamable = crew_mod.beamable;
    pub const raceMayBeam = crew_mod.raceMayBeam;
    pub const raceBoarding = crew_mod.raceBoarding;
    pub const checkDerelict = crew_mod.checkDerelict;
    pub const maxCrew = crew_mod.maxCrew;
    pub const updateDecommission = crew_mod.updateDecommission;
    pub const recycleRemaining = crew_mod.recycleRemaining;
    pub const beingRecycled = crew_mod.beingRecycled;
    pub const recycle = crew_mod.recycle;
    pub const updateTransport = crew_mod.updateTransport;
    pub const sendParty = crew_mod.sendParty;
    pub const updateBoarding = crew_mod.updateBoarding;
    pub const updateCrew = crew_mod.updateCrew;
    pub const crewCapacity = crew_mod.crewCapacity;
    // repair.zig
    pub const orderRepair = repair_mod.orderRepair;
    pub const orderPriorityRepair = repair_mod.orderPriorityRepair;
    pub const orderMend = repair_mod.orderMend;
    pub const canMend = repair_mod.canMend;
    pub const mending = repair_mod.mending;
    pub const friends = repair_mod.friends;
    pub const nearestFacility = repair_mod.nearestFacility;
    pub const needsRepair = repair_mod.needsRepair;
    pub const dryDock = repair_mod.dryDock;
    pub const repairDock = repair_mod.repairDock;
    pub const unloadDock = repair_mod.unloadDock;
    pub const dockAt = repair_mod.dockAt;
    pub const repairLineAhead = repair_mod.repairLineAhead;
    pub const inLine = repair_mod.inLine;
    pub const playAnim = repair_mod.playAnim;
    pub const repairDockAnim = repair_mod.repairDockAnim;
    pub const updateYardAnim = repair_mod.updateYardAnim;
    pub const slideInLine = repair_mod.slideInLine;
    pub const leaveDock = repair_mod.leaveDock;
    pub const repairLineBack = repair_mod.repairLineBack;
    pub const repairSideOffset = repair_mod.repairSideOffset;
    pub const repairQueueSpot = repair_mod.repairQueueSpot;
    pub const repairLineDir = repair_mod.repairLineDir;
    pub const hermite = repair_mod.hermite;
    pub const startSpline = repair_mod.startSpline;
    pub const followSpline = repair_mod.followSpline;
    pub const updateRepair = repair_mod.updateRepair;
    pub const updateMend = repair_mod.updateMend;
    pub const updateRepairWork = repair_mod.updateRepairWork;
    pub const aiShouldRepair = repair_mod.aiShouldRepair;
    // mining.zig
    pub const nearest = mining_mod.nearest;
    pub const sourceKind = mining_mod.sourceKind;
    pub const hasKind = mining_mod.hasKind;
    pub const isDock = mining_mod.isDock;
    pub const resourceOf = mining_mod.resourceOf;
    pub const approach = mining_mod.approach;
    pub const orbitRadius = mining_mod.orbitRadius;
    pub const orbit = mining_mod.orbit;
    pub const orbitAt = mining_mod.orbitAt;
    pub const beamOn = mining_mod.beamOn;
    pub const miningFactor = mining_mod.miningFactor;
    pub const mineResource = mining_mod.mineResource;
    pub const justDepleted = mining_mod.justDepleted;
    pub const sayDepleted = mining_mod.sayDepleted;
    pub const activeMiner = mining_mod.activeMiner;
    pub const updateMining = mining_mod.updateMining;
    pub const updateOrbitals = mining_mod.updateOrbitals;
    // environment.zig
    pub const updateVisibility = environment_mod.updateVisibility;
    pub const ScanArea = environment_mod.ScanArea;
    pub const sharedWithAllies = environment_mod.sharedWithAllies;
    pub const detectCloaked = specials_mod.detectCloaked;
    pub const keepUnlimited = environment_mod.keepUnlimited;
    pub const nebulaDeathWarning = environment_mod.nebulaDeathWarning;
    pub const dangerousNebulaAt = environment_mod.dangerousNebulaAt;
    pub const updateNebula = environment_mod.updateNebula;
    pub const updateSystems = environment_mod.updateSystems;
    pub const updateStorms = environment_mod.updateStorms;
    pub const updateBlackHoles = environment_mod.updateBlackHoles;
    // ferengi.zig
    pub const updateFerengi = ferengi_mod.updateFerengi;
    pub const processFerengiTraders = ferengi_mod.processFerengiTraders;
    pub const updateFerengiTrade = ferengi_mod.updateFerengiTrade;
    pub const ferengiGoHome = ferengi_mod.ferengiGoHome;
    pub const stationNeedingFerengi = ferengi_mod.stationNeedingFerengi;
    pub const cargoProfitFrom = ferengi_mod.cargoProfitFrom;
    pub const offMapPoint = ferengi_mod.offMapPoint;
    pub const steer = ferengi_mod.steer;
    pub const tractorRange = ferengi_mod.tractorRange;
    pub const salvageable = ferengi_mod.salvageable;
    pub const updateSalvage = ferengi_mod.updateSalvage;
    pub const sq = ferengi_mod.sq;
    pub const salvaged = ferengi_mod.salvaged;
    // trade.zig
    pub const isTradingStation = trade_mod.isTradingStation;
    pub const nearestTradingStation = trade_mod.nearestTradingStation;
    pub const setTradeCargo = trade_mod.setTradeCargo;
    pub const orderTrade = trade_mod.orderTrade;
    pub const raceTrades = trade_mod.raceTrades;
    pub const mayTradeAt = trade_mod.mayTradeAt;
    pub const orderTradeStart = trade_mod.orderTradeStart;
    pub const orderTradeEnd = trade_mod.orderTradeEnd;
    pub const buyResource = trade_mod.buyResource;
    pub const sellResource = trade_mod.sellResource;
    pub const recycleResource = trade_mod.recycleResource;
    pub const needResourceExchange = trade_mod.needResourceExchange;
    pub const aiRecycleResources = trade_mod.aiRecycleResources;
    pub const exchangeButtonNumber = trade_mod.exchangeButtonNumber;
    pub const recycleButtonNumber = trade_mod.recycleButtonNumber;
    pub const cargoProfit = trade_mod.cargoProfit;
    pub const tradeStock = trade_mod.tradeStock;
    pub const updateTrade = trade_mod.updateTrade;
    // wormholes.zig
    pub const linkWormholes = wormholes_mod.linkWormholes;
    pub const mayGoThrough = wormholes_mod.mayGoThrough;
    pub const setWormholeTeam = wormholes_mod.setWormholeTeam;
    pub const isWormhole = wormholes_mod.isWormhole;
    pub const orderWormhole = wormholes_mod.orderWormhole;
    pub const stuffIntoWormhole = wormholes_mod.stuffIntoWormhole;
    pub const stuffed_stage = wormholes_mod.stuffed_stage;
    pub const moveAfterWormhole = wormholes_mod.moveAfterWormhole;
    pub const wormholeRoute = wormholes_mod.wormholeRoute;
    pub const wormholeEntry = wormholes_mod.wormholeEntry;
    pub const wormholeSpline = wormholes_mod.wormholeSpline;
    pub const followWormhole = wormholes_mod.followWormhole;
    pub const updateWormholeTrip = wormholes_mod.updateWormholeTrip;
    pub const updateWormholes = wormholes_mod.updateWormholes;
};

/// The Admiral's Log class of a craft (ships and stations; not planets
/// or other objects), or null.
/// The Species 8472 mothership (8472_mothership.odf), which the build
/// time option and the mothership movement option leave out.
pub fn isMothershipType(t: *const ObjectType) bool {
    const name = if (std.ascii.endsWithIgnoreCase(t.odf, ".odf")) t.odf[0 .. t.odf.len - 4] else t.odf;
    return std.ascii.eqlIgnoreCase(name, "8472_mothership");
}

pub fn isMothership(e: *const Entity) bool {
    return isMothershipType(e.object_type orelse return false);
}

pub fn craftClass(e: *const Entity) ?u8 {
    const t = e.object_type orelse return null;
    const station = types.isStation(t.kind);
    if (t.kind != .ship and !station) return null;
    return debrief.classIndex(t.ship_class, station);
}

/// The Admiral's Log record for a craft joining its team at `tick`.
pub fn craftRecord(e: *const Entity, tick: u64) ?debrief.Craft {
    const class = craftClass(e) orelse return null;
    const t = e.object_type.?;
    return .{
        .entity = e.id,
        .odf = e.odf,
        .unit_name = t.unit_name,
        .name = shipName(e),
        .team = e.team,
        .class = class,
        .cost = t.costs.dilithium + t.costs.metal + t.costs.latinum + t.costs.biomatter,
        .station = class == debrief.station_class,
        .noncombat = t.ship_type == 'N',
        .tick = tick,
    };
}

/// A craft's own name: one of its type's `craftNames`, picked by id.
pub fn shipName(e: *const Entity) []const u8 {
    const t = e.object_type orelse return "";
    if (t.craft_names.len == 0) return "";
    return t.craft_names[(e.id *% 2654435761) % t.craft_names.len];
}

/// The steepest pitch a ship takes (an assumption: the smooth physics
/// gives rates, not a limit).
const max_pitch: f32 = std.math.pi / 4.0;

/// cSmoothControl: the pitch servoes towards the direction to the point
/// the ship is heading for (ServoDirection: atan2(dy, horizontal
/// distance)), at `pitchOmega` (x `pitchOmegaFractionAtRest` when
/// stopped); with no height to change, back to `pitchDefault`.
fn updatePitch(e: *Entity) void {
    const m = e.movement;
    if (!m.canMove()) return;
    // A Borg colony ship aiming its beam holds the colonising pose.
    if (e.colony_aiming and e.duty == .colonize) return;
    var want = m.pitch_default;
    if (e.target) |t| {
        const dy = t[1] - e.position[1];
        const dx = t[0] - e.position[0];
        const dz = t[2] - e.position[2];
        // Climbing on the spot still noses up, as it would moving off.
        const along = @max(@sqrt(dx * dx + dz * dz), @max(e.movement.max_speed, 10));
        if (@abs(dy) > 1) want = fmath.atan2(dy, along);
    }
    want = std.math.clamp(want, -max_pitch, max_pitch);
    const rate = (if (m.pitch_omega > 0) m.pitch_omega else m.turn_rate) * (if (e.speed < 1) m.pitch_rest else 1);
    const step = @max(rate, 0.05) * dt;
    e.pitch += std.math.clamp(want - e.pitch, -step, step);
}

fn moveEntity(e: *Entity, max_speed: f32) void {
    const target = e.target orelse {
        // Idle: any speed it was given (a black hole's pull) is braked
        // away at its acceleration, moving it along its heading meanwhile.
        if (e.speed != 0) {
            const dv = e.movement.accel * e.movement.max_speed * dt;
            e.speed = if (e.speed > 0) @max(0, e.speed - dv) else @min(0, e.speed + dv);
            e.position[0] += fmath.sin(e.heading) * e.speed * dt;
            e.position[2] += fmath.cos(e.heading) * e.speed * dt;
        }
        return;
    };
    // Climb or descend towards the target's height at up to half speed.
    const dy = target[1] - e.position[1];
    const climb = @max(e.movement.max_speed * 0.5, 10) * dt;
    e.position[1] += std.math.clamp(dy, -climb, climb);
    const dx = target[0] - e.position[0];
    const dz = target[2] - e.position[2];
    const dist = @sqrt(dx * dx + dz * dz);
    const last = e.goal == null or distance2(target, e.goal.?) < 1;
    // Intermediate waypoints count as passed within the ship's turning
    // radius (at most a path cell), so it never circles one it cannot
    // turn tightly enough to hit.
    const turn_radius = e.speed / @max(e.movement.turn_rate, 0.1);
    if (!last and dist <= @max(e.speed * dt, @min(turn_radius, nav.cell), 1)) {
        // Pass at speed (the climb carries on towards the next one).
        e.target = null;
        return;
    }
    if (dist <= @max(e.speed * dt, 1)) {
        e.position[0] = target[0];
        e.position[2] = target[2];
        // Stop on the last point.
        e.speed = 0;
        if (@abs(target[1] - e.position[1]) < 0.5) e.target = null;
        return;
    }
    // Turn towards the target, limited by the turn rate.
    const wanted = fmath.atan2(dx, dz);
    var diff = wanted - e.heading;
    while (diff > std.math.pi) diff -= std.math.tau;
    while (diff < -std.math.pi) diff += std.math.tau;
    const max_turn = e.movement.turn_rate * dt;
    e.heading += std.math.clamp(diff, -max_turn, max_turn);
    // Accelerate when roughly facing the target; slow down to stop on it.
    const facing = @abs(diff) < 0.5;
    // Braking is planned at impulse rates (warp ends before arrival); only
    // the last waypoint needs stopping on, intermediate ones are passed.
    const stop_speed = if (last) @sqrt(2 * e.movement.accel * e.movement.max_speed * dist) else max_speed;
    // Turning: slow enough that the turning circle fits inside the
    // distance left (else the ship would circle the point).
    const turning = @min(e.movement.max_speed * 0.25, dist * e.movement.turn_rate * 0.5);
    const goal = if (facing) @min(max_speed, stop_speed) else turning;
    const dv = e.movement.accel * max_speed * dt;
    e.speed = if (e.speed < goal) @min(goal, e.speed + dv) else @max(goal, e.speed - dv);
    e.position[0] += fmath.sin(e.heading) * e.speed * dt;
    e.position[2] += fmath.cos(e.heading) * e.speed * dt;
}

fn distance2(a: [3]f32, b: [3]f32) f32 {
    return World.distance(a, b);
}

/// Spawns every BZN object, with types from `table`. Strings point into
/// `map` and the table's ODF database.
/// Campaign missions: every team starts with its race's starting
/// resources (the map's player slots give the races), else `fallback`.
pub fn setMissionStarting(world: *World, table: *types.Table, map: *const bzn.Bzn, fallback: Resources) !void {
    world.setStartingResources(fallback);
    var slot_arena = std.heap.ArenaAllocator.init(world.gpa);
    defer slot_arena.deinit();
    const slots = try bzn.playerSlots(slot_arena.allocator(), map.header);
    for (slots, 0..) |slot, i| {
        if (i == 0 or i >= economy.max_teams or slot.race.len == 0) continue;
        const race = skirmish.raceOdf(slot.race) orelse continue;
        world.teams[i] = economy.raceStarting(world.gpa, table.db, race, fallback);
    }
}

pub fn loadMap(world: *World, table: *types.Table, map: *const bzn.Bzn) !void {
    // Objects made later (a mining station's free freighter, salvage)
    // look their types up here.
    world.table = table;
    var slot_arena = std.heap.ArenaAllocator.init(world.gpa);
    defer slot_arena.deinit();
    const slots = try bzn.playerSlots(slot_arena.allocator(), map.header);
    world.setDiplomacy(slots);
    world.bounds = bzn.mapBounds(map.header);
    for (slots, 0..) |slot, i| {
        if (i >= economy.max_teams or slot.race.len == 0) continue;
        if (skirmish.raceOdf(slot.race)) |r| {
            world.race_crew[i] = economy.raceCrew(world.gpa, table.db, r);
            world.crew_rate[i] = world.race_crew[i].rate;
        }
    }
    const first = world.next_id;
    for (map.objects) |o| {
        const t = try table.get(o.odf);
        var e = makeEntity(t, o.team, o.position, fmath.atan2(o.transform[6], o.transform[8]), o.label);
        // Map objects keep their ODF name as written.
        e.odf = o.odf;
        // Freighters on the map go mining from the start.
        if (t.miner != null and o.team > 0) e.mine_state = .to_moon;
        // Stations placed on a map keep the crew saved with them (Craft::
        // Load reads a float, then the crew, Craft +0x1dc: the sixth value
        // of a station's class data), e.g. 800 for fed01's starbase,
        // where a new one would start with its crewCost.
        if (types.isStation(t.kind)) if (mapCrew(o)) |c| {
            e.crew = c;
        };
        // Ships too: their class data starts with Craft::Load's float and
        // then the crew (+0x1dc), held to the full crew (+0x1c4). A crewed
        // ship saved with none (fed03's wrecks) is derelict from the start
        // (Craft::CheckDerelict).
        if (t.kind == .ship) if (mapShipCrew(o)) |c| {
            e.crew = std.math.clamp(c, 0, crew_mod.maxCrew(&e));
        };
        // Craft saved damaged start damaged, e.g. fed07's Allegheny (1/7
        // of its hull), which the mission has the player repair. The map's
        // maximum hull counts, not the class's, and full shields of the
        // same size (Craft::Load 0x4c2834).
        if (t.kind == .ship or types.isStation(t.kind)) if (mapHull(o)) |hull| {
            e.max_health = hull.max;
            e.health = hull.max * hull.fraction;
            e.max_shields = hull.max;
            e.shields = if (e.crewless()) 0 else hull.max;
        };
        _ = try world.spawn(e);
    }
    // Wormholes name their partner by its saved handle (the first value of
    // their class data) and the station that keeps them up by its object
    // number (the second: Wormhole::Load 0x4a6570, +0x1b4).
    for (map.objects, 0..) |o, i| {
        const t = try table.get(o.odf);
        if (t.kind != .wormhole or o.payload.len == 0) continue;
        if (o.payload.len > 1) if (o.payload[1].asU32()) |station| if (station != 0) for (map.objects, 0..) |p, j| if (p.sequence == station and j != i) {
            if (world.get(first + @as(u32, @intCast(i)))) |w| w.wormhole_station = first + @as(u32, @intCast(j));
            break;
        };
        const partner = o.payload[0].asU32() orelse continue;
        for (map.objects, 0..) |p, j| if (p.handle == partner and j != i) {
            world.linkWormholes(first + @as(u32, @intCast(i)), first + @as(u32, @intCast(j)));
            break;
        };
    }
    try world.buildNav();
}

/// The crew a map object was saved with (the sixth value of its class
/// data, a float), if it has one above 0.
fn mapCrew(o: bzn.Object) ?f32 {
    if (o.payload.len < 6) return null;
    const v = o.payload[5];
    if (v.tag != .f32 or v.data.len != 4) return null;
    const c: f32 = @bitCast(std.mem.readInt(u32, v.data[0..4], .little));
    return if (std.math.isFinite(c) and c > 0 and c < 1e7) c else null;
}

/// The part of its hull a map object was saved with, if not all of it.
/// GameObject::Load (0x4d2ce0) reads a 32 byte name, a bool, two integers
/// and a bool (not in old versions), then the fraction (+0x158), the
/// current (+0x15c, recomputed) and the maximum hull (+0x160). The class
/// data before it varies, so the name is what to look for.
/// The original also takes the maximum from the map; ours is the ODF's.
const MapHull = struct { fraction: f32, max: f32 };

fn mapHull(o: bzn.Object) ?MapHull {
    for (o.payload, 0..) |name, i| {
        if (name.tag != .chars or name.data.len != 32) continue;
        const v = o.payload[i + 1 ..];
        if (v.len < 7) return null;
        if (v[0].tag != .byte or v[1].tag != .i32 or v[2].tag != .i32) continue;
        const at: usize = if (v[3].tag == .byte) 4 else 3;
        var f: [3]f32 = undefined;
        for (&f, v[at..][0..3]) |*x, val| {
            if (val.tag != .f32 or val.data.len != 4) return null;
            x.* = @bitCast(std.mem.readInt(u32, val.data[0..4], .little));
        }
        // Objects without a hull are saved with 0 of 0. A fraction that
        // is not positive counts as full (0x4d2e3d).
        if (!(f[2] > 0) or !std.math.isFinite(f[2])) return null;
        return .{ .fraction = if (f[0] > 0) @min(f[0], 1) else 1, .max = f[2] };
    }
    return null;
}

/// The crew a ship was saved with: the second value of its class data
/// (Craft::Load, 0x4c2340, reads +0x1c0 and then the crew, +0x1dc).
fn mapShipCrew(o: bzn.Object) ?f32 {
    if (o.payload.len < 2) return null;
    const v = o.payload[1];
    if (v.tag != .f32 or v.data.len != 4) return null;
    const c: f32 = @bitCast(std.mem.readInt(u32, v.data[0..4], .little));
    return if (std.math.isFinite(c) and c >= 0 and c < 1e7) c else null;
}

const testing = std.testing;

test "mission switches: kept on the map, decommission, cannot die" {
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.bounds = .{ .{ 0, -100, 0 }, .{ 1000, 100, 1000 } };
    const t: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .costs = .{ .crew = 10 }, .movement = .{ .max_speed = 50 } };
    const a = try w.spawn(makeEntity(&t, 1, .{ 500, 0, 500 }, 0, "a"));
    const out = try w.spawn(makeEntity(&t, 1, .{ 2000, 0, 500 }, 0, "out"));
    try testing.expect(w.get(a).?.force_onto_map);
    try testing.expect(!w.get(out).?.force_onto_map);
    w.get(a).?.position = .{ 990, 0, -5 };
    w.keepOnMap(w.get(a).?);
    try testing.expectApproxEqAbs(@as(f32, 899.9), w.get(a).?.position[0], 0.01);
    try testing.expectEqual(@as(f32, 100), w.get(a).?.position[2]);
    w.get(a).?.can_decommission = false;
    w.orderDecommission(a);
    try testing.expect(w.get(a).?.duty != .decommission);
    // Cannot die: the hull stops at 1 and the crew is spared, unless it
    // can be derelicted.
    const e = w.get(a).?;
    e.crew = 10;
    e.cannot_die = true;
    w.applyDamage(e, 500, .{ .hull_crew_modifier = 50 });
    try testing.expectEqual(@as(f32, 1), e.health);
    try testing.expectEqual(@as(f32, 10), e.crew);
    e.derelictable = true;
    e.shields = 100;
    w.applyDamage(e, 500, .{ .damage_threshold = 1, .shield_crew_modifier = 50 });
    try testing.expect(e.crew < 10);
}

test "mission switches: ally station attacks, system damage, self-repair, warp" {
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    var sub: [5]f32 = @splat(0);
    sub[@backingInt(types.Subsystem.engines)] = 50;
    const station: ObjectType = .{ .odf = "st", .kind = .station, .max_health = 100 };
    const ship: ObjectType = .{ .odf = "sh", .kind = .ship, .max_health = 100, .subsystems = sub, .repair_times = @splat(10), .weapons = &.{.{ .odf = "w", .range = 500 }} };
    w.setAlliances(&.{ 0, 1, 1 });
    const own = try w.spawn(makeEntity(&station, 2, .{ 0, 0, 0 }, 0, "st"));
    const s = try w.spawn(makeEntity(&ship, 1, .{ 100, 0, 0 }, 0, "sh"));
    w.get(own).?.seen = 0xffff;
    w.orderAttack(s, own);
    w.orderAttack(s, own);
    try testing.expectEqual(@as(u32, 1), w.station_attacks[2][1]);
    // Script damage takes the system down; without self-repair it stays.
    w.damageSystem(s, .engines, 80);
    try testing.expectEqual(@as(f32, 0), w.get(s).?.systems[0]);
    w.get(s).?.can_self_repair = false;
    w.get(s).?.crew = 10;
    for (0..20) |_| w.step();
    try testing.expectEqual(@as(f32, 0), w.get(s).?.systems[0]);
    w.allow_warp = false;
    try testing.expect(!w.allow_warp);
}

test "colony ship colonises a planet with pods, then lands on it" {
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.pop_levels = .{ 0, 300, 600, 900, 1200 };
    const planet: ObjectType = .{ .odf = "p", .kind = .planet, .max_health = 1, .radius = 200, .colonizable = true, .civ_level = 2 };
    const barren: ObjectType = .{ .odf = "b", .kind = .planet, .max_health = 1, .radius = 200 };
    const pods = [_]types.Special{.{ .odf = "pod", .effect_class = "ColonizerPod", .kind = .colonize, .range = 1000, .cooldown = 1, .need_target = true, .value = 120, .pod_orbit = 150 }};
    const colony: ObjectType = .{ .odf = "c", .kind = .ship, .max_health = 100, .colony_ship = true, .specials = &pods, .costs = .{ .crew = 100 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    const p = try w.spawn(makeEntity(&planet, 0, .{ 3000, 0, 0 }, 0, "p"));
    const b = try w.spawn(makeEntity(&barren, 0, .{ -2000, 0, 0 }, 0, "b"));
    const c = try w.spawn(makeEntity(&colony, 3, .{ 0, 0, 0 }, 0, "c"));
    // A barren planet cannot be colonised.
    w.orderColonize(c, b);
    try testing.expect(w.get(c).?.duty != .colonize);
    w.orderColonize(c, p);
    try testing.expectEqual(Duty.colonize, w.get(c).?.duty);
    var saw_landing = false;
    // The descent is slow (5 x scale units a second).
    for (0..20000) |_| {
        w.step();
        if (w.get(c).?.duty == .land) saw_landing = true;
        if (!w.get(c).?.alive) break;
    }
    const pl = w.get(p).?;
    // The sparse level's colonists in pods of 120 (120, 120, 60); the
    // ship gave the planet its crew and went down into it.
    try testing.expect(saw_landing);
    try testing.expect(!w.get(c).?.alive);
    try testing.expectEqual(@as(i32, 3), pl.colonized_by);
    // (It has grown a little since, being at the sparse level.)
    try testing.expect(pl.population >= 300 and pl.population < 400);
    try testing.expectEqual(@as(f32, 100), pl.crew);
    try testing.expectEqual(@as(u32, 0), w.activeColonizer(pl));
    // Another team cannot colonise it now.
    const other = try w.spawn(makeEntity(&colony, 2, .{ 0, 0, 500 }, 0, "o"));
    w.orderColonize(other, p);
    try testing.expect(w.get(other).?.duty != .colonize);
}

test "a Borg colony ship lies along the planet's normal and beams colonists until its energy runs short" {
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.pop_levels = .{ 0, 300, 600, 900, 1200 };
    const planet: ObjectType = .{ .odf = "p", .kind = .planet, .max_health = 1, .radius = 200, .colonizable = true, .civ_level = 4 };
    // gcolbeam / colbeam: every 5 s, 100 colonists over 4 s, shown 4.6 s.
    const beam = [_]types.Special{.{ .odf = "beam", .effect_class = "colonybm", .kind = .colonize, .cost = 100, .range = 600, .cooldown = 5, .need_target = true, .value = 100, .rate = 4, .duration = 4.6 }};
    const colony: ObjectType = .{ .odf = "c", .kind = .ship, .max_health = 100, .colony_ship = true, .specials = &beam, .max_special_energy = 200, .costs = .{ .crew = 100 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    // The planet sits above the ships' plane.
    const p = try w.spawn(makeEntity(&planet, 0, .{ 2000, 300, 0 }, 0, "p"));
    const c = try w.spawn(makeEntity(&colony, 3, .{ 0, 0, 0 }, 0, "c"));
    w.orderColonize(c, p);
    var beamed = false;
    var mid_beam: f32 = -1;
    for (0..60 * 60) |_| {
        w.step();
        const ship = w.get(c).?;
        if (ship.duty != .colonize) break;
        if (w.colony_beams.items.len > 0 and !beamed) {
            beamed = true;
            // Fired only once its up axis lies along the planet's normal.
            const pl = w.get(p).?;
            const d: [3]f32 = .{ ship.position[0] - pl.position[0], ship.position[1] - pl.position[1], ship.position[2] - pl.position[2] };
            const len = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
            const up = colonize_mod.upAxis(ship.heading, ship.pitch);
            try testing.expect((up[0] * d[0] + up[1] * d[1] + up[2] * d[2]) / len >= 0.98);
            // The colonists arrive over the beam's time, not at once.
            try testing.expect(pl.population < 100);
        }
        if (beamed and mid_beam < 0 and w.colony_beams.items.len > 0 and w.tick % 20 == 0) mid_beam = w.get(p).?.population;
    }
    const ship = w.get(c).?;
    const pl = w.get(p).?;
    try testing.expect(beamed);
    try testing.expect(mid_beam > 0 and mid_beam < 100);
    // The first beam carries its 100; the second leaves the energy short
    // of 100, the order ends and the beam with it (the original cuts it
    // the same way).
    try testing.expect(pl.population >= 100 and pl.population < 120);
    try testing.expectEqual(@as(usize, 0), w.colony_beams.items.len);
    try testing.expectEqual(@as(i32, 3), pl.colonized_by);
    try testing.expect(ship.alive);
    try testing.expect(pl.crew > 0 and ship.crew > 0 and ship.crew + pl.crew == 100);
}

test "move order arrives and stops" {
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const id = try w.spawn(.{ .id = 0, .odf = "fdestroy", .label = "a", .team = 1, .position = .{ 0, 0, 0 }, .heading = 0, .movement = .{ .max_speed = 140, .accel = 0.9, .turn_rate = 0.9 } });
    w.order(id, .{ 1000, 0, 500 });
    var ticks: usize = 0;
    while (w.get(id).?.target != null and ticks < 1000) : (ticks += 1) w.step();
    const e = w.get(id).?;
    try testing.expect(ticks < 1000);
    try testing.expectEqual([3]f32{ 1000, 0, 500 }, e.position);
    try testing.expectEqual(@as(f32, 0), e.speed);
}

test "identical runs hash identically" {
    var hashes: [2]u64 = undefined;
    for (&hashes) |*h| {
        var w = World.init(testing.allocator, 42);
        defer w.deinit();
        for (0..20) |i| {
            const f: f32 = @floatFromInt(i);
            const id = try w.spawn(.{ .id = 0, .odf = "x", .label = "x", .team = 1, .position = .{ f * 50, 0, 0 }, .heading = f, .movement = .{ .max_speed = 100 + f, .accel = 0.9, .turn_rate = 0.9 } });
            w.order(id, .{ 2000 - f * 30, 0, 1500 + f * 10 });
        }
        for (0..300) |_| w.step();
        h.* = w.hash();
    }
    try testing.expectEqual(hashes[0], hashes[1]);
}

test "combat: an armed ship destroys an enemy, neutrals are left alone" {
    const gun: types.Weapon = .{ .odf = "gun", .range = 500, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 10, .speed = 1e6 } };
    const torp: types.Weapon = .{ .odf = "torp", .range = 600, .shot_delay = 2, .hit_chance = 1, .ordnance = .{ .damage = 30, .speed = 300, .life_span = 4 } };
    const weapons = [_]types.Weapon{ gun, torp };
    const armed: ObjectType = .{ .odf = "armed", .kind = .ship, .max_health = 100, .range_scan = 800, .weapons = &weapons };
    const hull: ObjectType = .{ .odf = "hull", .kind = .ship, .max_health = 100 };

    var w = World.init(testing.allocator, 7);
    defer w.deinit();
    const a = try w.spawn(.{ .id = 0, .odf = "armed", .label = "a", .team = 1, .position = .{ 0, 0, 0 }, .heading = 0, .movement = .{}, .object_type = &armed, .health = 100 });
    const b = try w.spawn(.{ .id = 0, .odf = "hull", .label = "b", .team = 2, .position = .{ 0, 0, 400 }, .heading = 0, .movement = .{}, .object_type = &hull, .health = 100 });
    const n = try w.spawn(.{ .id = 0, .odf = "hull", .label = "n", .team = 0, .position = .{ 0, 0, 100 }, .heading = 0, .movement = .{}, .object_type = &hull, .health = 100 });
    var ticks: usize = 0;
    while (w.get(b).?.alive and ticks < 1000) : (ticks += 1) w.step();
    try testing.expect(!w.get(b).?.alive);
    try testing.expectEqual(@as(f32, 100), w.get(n).?.health);
    try testing.expect(w.get(a).?.alive);
    try testing.expectEqualSlices(u32, &.{b}, w.destroyed.items);
    // 10 + 30 in the first volley (torpedo arrives after ~1.3 s), then 10/s
    // and 30 per 2 s: about 4 s.
    try testing.expect(ticks > 20 and ticks < 80);
}

test "diplomacy: allies and inactive teams are not attacked" {
    const gun: types.Weapon = .{ .odf = "gun", .range = 500, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 10, .speed = 1e6 } };
    const weapons = [_]types.Weapon{gun};
    const armed: ObjectType = .{ .odf = "armed", .kind = .ship, .max_health = 100, .range_scan = 800, .weapons = &weapons };
    var w = World.init(testing.allocator, 7);
    defer w.deinit();
    const slots = [_]bzn.PlayerSlot{
        .{ .kind = "empty", .race = "", .colour = null },
        .{ .kind = "player", .race = "federation", .colour = null },
        .{ .kind = "ai-mission", .race = "federation", .colour = null },
        .{ .kind = "ai-mission", .race = "borg", .colour = null },
    };
    w.setDiplomacy(&slots);
    // Sides: teams 1 and 2 together, team 3 alone.
    w.setAlliances(&.{ 0, 1, 1, 2 });
    var ids: [5]u32 = undefined;
    for (&ids, [_]i32{ 1, 2, 8, 3, 0 }, 0..) |*id, team, i| {
        const f: f32 = @floatFromInt(i);
        id.* = try w.spawn(.{ .id = 0, .odf = "armed", .label = "x", .team = team, .position = .{ f * 50, 0, 0 }, .heading = 0, .movement = .{}, .object_type = &armed, .health = 100 });
    }
    for (0..200) |_| w.step();
    try testing.expect(w.get(ids[0]).?.alive or w.get(ids[1]).?.alive);
    try testing.expectEqual(@as(f32, 100), w.get(ids[2]).?.health); // team 8: no slot
    try testing.expectEqual(@as(f32, 100), w.get(ids[4]).?.health); // neutral
    try testing.expect(!w.get(ids[3]).?.alive); // team 3 vs the allied 1 and 2
    try testing.expect(w.get(ids[0]).?.alive and w.get(ids[1]).?.alive);
}

test "damage model: shields, recharge, subsystems, crew" {
    const ship: ObjectType = .{
        .odf = "ship",
        .kind = .ship,
        .max_health = 100,
        .shield_rate = 10,
        .shield_delay = 1,
        .subsystems = .{ 20, 20, 20, 20, 20 },
        .repair_times = @splat(1),
        .costs = .{ .crew = 100 },
        // Shields down: every hit goes to the engines.
        .hit_percent = .{ 0, 100, 0, 0, 0, 0, 0 },
        .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 1 },
    };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const id = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "s"));
    const e = w.get(id).?;
    const phaser: types.Ordnance = .{ .damage = 0, .damage_threshold = 20, .shield_crew_modifier = 0.5, .hull_crew_modifier = 0.1 };

    w.applyDamage(e, 30, phaser);
    // SHIELD_DAMAGE_PROTECTION (0.8) of it to the shields, the rest to
    // the engines.
    try testing.expectApproxEqAbs(@as(f32, 76), e.shields, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 14), e.systems[0], 0.001);
    // (24 - 20) x 0.5 % of 100 crew, plus 1.
    try testing.expectApproxEqAbs(@as(f32, 97), e.crew, 0.001);
    // Shields that are up keep recharging, 10 per second.
    for (0..tick_rate) |_| w.step();
    try testing.expectApproxEqAbs(@as(f32, 86), e.shields, 0.01);

    // Break through: 88 for 86 shields, so 22 + 2 to the engines (15
    // after a second of repair), which are destroyed; the other 9 goes
    // to the hull.
    w.applyDamage(e, 110, phaser);
    try testing.expectEqual(@as(f32, 0), e.shields);
    try testing.expectEqual(@as(f32, 0), e.systems[0]);
    try testing.expect(!e.canMove());
    try testing.expectApproxEqAbs(@as(f32, 91), e.health, 0.01);
    // Shields down: no recharge for shieldDelay.
    for (0..tick_rate / 2) |_| w.step();
    try testing.expectEqual(@as(f32, 0), e.shields);
    for (0..tick_rate) |_| w.step();
    try testing.expect(e.shields > 0);
    w.order(id, .{ 0, 0, 500 });
    w.step();
    try testing.expectEqual(@as(f32, 0), e.position[2]);
    // Engines repair and come back when fully repaired (20 points).
    var steps: usize = 0;
    while (!e.canMove() and steps < 2000) : (steps += 1) w.step();
    try testing.expect(e.canMove());
    try testing.expect(steps > 150);

    // Shield-piercing ordnance hits the parts directly.
    const before = e.shields;
    w.applyDamage(e, 5, .{ .ignore_shield = true });
    try testing.expectEqual(before, e.shields);
}

test "damage location: shares, destroyed systems, crew hits" {
    const ship: ObjectType = .{
        .odf = "ship",
        .kind = .ship,
        .max_health = 1000,
        .subsystems = .{ 20, 0, 0, 0, 0 },
        .hit_percent = .{ 25, 25, 25, 0, 0, 0, 0 },
        .crew_loss = .{ 10, 0, 0, 0, 0 },
        .costs = .{ .crew = 100 },
    };
    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    const e = w.get(try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "s"))).?;
    // No life support: its share goes to the engines and the hull.
    const p = w.hitChances(e, &ship);
    try testing.expectApproxEqAbs(@as(f32, 50), p[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0), p[1], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 50), p[6], 0.001);
    // Destroyed engines cost 10% of the crew plus one; after that every
    // hit is the hull's.
    e.shields = 0;
    e.systems[0] = 1;
    while (e.systems[0] > 0) w.applyDamage(e, 2, .{});
    try testing.expect(e.crew <= 89.001);
    const crew = e.crew;
    const health = e.health;
    for (0..20) |_| w.applyDamage(e, 1, .{});
    try testing.expectApproxEqAbs(health - 20, e.health, 0.001);
    try testing.expectEqual(crew, e.crew);
    // A crew hit: hullCrewModifier percent of the crew per point, plus
    // up to one.
    var crewed = ship;
    crewed.hit_percent = .{ 0, 0, 0, 0, 0, 0, 100 };
    e.object_type = &crewed;
    e.crew = 50;
    w.applyDamage(e, 4, .{ .hull_crew_modifier = 2 });
    try testing.expectApproxEqAbs(@as(f32, 50 - (2 * 50 * 4 * 0.01 + 1)), e.crew, 0.001);
}

/// A battle with pathfinding, warp, nebulae, shields and random hits.
fn goldenScenario(gpa: Allocator) !u64 {
    const gun: types.Weapon = .{ .odf = "gun", .range = 500, .shot_delay = 1.3, .hit_chance = 0.6, .fire_arc = 1.6, .ordnance = .{ .damage = 9, .damage_variance = 3, .speed = 1e6, .damage_threshold = 8, .shield_crew_modifier = 0.2, .hull_crew_modifier = 0.1 } };
    const torp: types.Weapon = .{ .odf = "torp", .range = 600, .shot_delay = 2, .hit_chance = 0.5, .ordnance = .{ .damage = 30, .damage_variance = 2, .speed = 300, .life_span = 4 } };
    const weapons = [_]types.Weapon{ gun, torp };
    const ship: ObjectType = .{
        .odf = "ship",
        .kind = .ship,
        .max_health = 150,
        .shield_rate = 1.5,
        .radius = 35,
        .range_scan = 2000,
        .subsystems = .{ 20, 20, 20, 20, 20 },
        .hit_percent = .{ 57, 5, 8.5, 5, 8, 8, 8.5 },
        .costs = .{ .crew = 80 },
        .weapons = &weapons,
        .movement = .{ .max_speed = 100, .warp_speed = 400, .accel = 0.9, .turn_rate = 0.9 },
    };
    const field: ObjectType = .{ .odf = "field", .kind = .asteroid, .field_radius = 150 };
    const neb: ObjectType = .{ .odf = "neb", .kind = .nebula, .effect_radius = 300, .nebula = .{ .nebula_type = 2, .damage = 25 } };
    var w = World.init(gpa, 1234);
    defer w.deinit();
    for (0..9) |i| _ = try w.spawn(makeEntity(&field, 0, .{ 2500, 0, @as(f32, @floatFromInt(i)) * 220 - 900 }, 0, "f"));
    _ = try w.spawn(makeEntity(&neb, 0, .{ 2500, 0, 1800 }, 0, "n"));
    for (0..12) |i| {
        const f: f32 = @floatFromInt(i);
        _ = try w.spawn(makeEntity(&ship, @intCast(1 + i % 2), .{ if (i % 2 == 0) 0 else 5000, 0, f * 60 }, f * 0.7, "s"));
    }
    try w.buildNav();
    for (w.entities.items) |e| if (e.team == 1) w.order(e.id, .{ 4200, 0, 300 });
    for (0..900) |_| w.step();
    return w.hash();
}

test "golden hash: identical on every OS" {
    // The same simulation must produce exactly this state hash on every
    // platform (CI runs this test on Linux, Windows and macOS). If a
    // deliberate change to the simulation alters it, update the value.
    try testing.expectEqual(@as(u64, 12916183697635158868), try goldenScenario(testing.allocator));
}

test "artillery: the shell lands where the target was and its shockwave does the damage" {
    const art: types.Weapon = .{ .odf = "art", .range = 1200, .shot_delay = 5, .ordnance = .{ .class_label = "artillery", .speed = 300, .life_span = 12, .blast = .{ .radius = 150, .rate = 60, .damage = 160 } } };
    const pulse: types.Weapon = .{ .odf = "pulse", .range = 900, .shot_delay = 1, .ordnance = .{ .damage = 10, .speed = 1e6 } };
    const arts = [_]types.Weapon{art};
    const pulses = [_]types.Weapon{pulse};
    const ship: ObjectType = .{ .odf = "arty", .kind = .ship, .max_health = 300, .radius = 12, .range_scan = 1200, .weapons = &arts, .movement = .{ .max_speed = 50, .accel = 5, .turn_rate = 3 } };
    const base: ObjectType = .{ .odf = "base", .kind = .starbase, .max_health = 6000, .radius = 122, .range_scan = 1200, .weapons = &pulses };
    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    const b = try w.spawn(makeEntity(&base, 2, .{ 0, 0, 0 }, 0, "b"));
    const s = try w.spawn(makeEntity(&ship, 1, .{ 3000, 0, 0 }, 0, "s"));
    w.get(b).?.shields = 0;
    w.orderAttack(s, b);
    for (0..60 * tick_rate) |_| w.step();
    // It holds 955 off the base's hull (1200 less the 245 buffer) and
    // out of the base's reach (900 plus both radii), shelling it.
    const d = World.distance(w.get(s).?.position, w.get(b).?.position);
    try testing.expect(d > 900 + 122 + 12 and d < 1200 + 122 + 12);
    try testing.expectEqual(@as(f32, 300), w.get(s).?.health);
    try testing.expect(w.get(b).?.health < 6000);
}

test "artillery: a shell whose life runs out expires without exploding" {
    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    const o: types.Ordnance = .{ .class_label = "artillery", .speed = 100, .life_span = 1, .blast = .{ .radius = 150, .rate = 60, .damage = 160 } };
    try w.shots.append(w.gpa, .{ .shooter = 0, .target = 0, .position = .{ 0, 0, 0 }, .speed = 100, .life = 1, .damage = 0, .hits = true, .mount = 0, .ordnance = o, .aim = .{ 1000, 0, 0 } });
    for (0..2 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(usize, 0), w.shots.items.len);
    try testing.expectEqual(@as(usize, 0), w.shockwaves.items.len);
}

test "combat is deterministic" {
    const gun: types.Weapon = .{ .odf = "gun", .range = 500, .shot_delay = 1.5, .hit_chance = 0.6, .ordnance = .{ .damage = 9, .damage_variance = 3, .speed = 1e6 } };
    const torp: types.Weapon = .{ .odf = "torp", .range = 600, .shot_delay = 2, .hit_chance = 0.5, .ordnance = .{ .damage = 30, .damage_variance = 2, .speed = 300, .life_span = 4 } };
    const weapons = [_]types.Weapon{ gun, torp };
    const armed: ObjectType = .{ .odf = "armed", .kind = .ship, .max_health = 300, .range_scan = 700, .weapons = &weapons, .movement = .{ .max_speed = 100, .accel = 0.9, .turn_rate = 0.9 } };
    var hashes: [2]u64 = undefined;
    for (&hashes) |*h| {
        var w = World.init(testing.allocator, 99);
        defer w.deinit();
        for (0..16) |i| {
            const f: f32 = @floatFromInt(i);
            _ = try w.spawn(.{ .id = 0, .odf = "armed", .label = "x", .team = @intCast(1 + i % 2), .position = .{ f * 40, 0, if (i % 2 == 0) 0 else 900 }, .heading = 0, .movement = armed.movement, .object_type = &armed, .health = 300 });
        }
        w.orderAttack(1, 2);
        w.order(3, .{ 300, 0, 600 });
        for (0..600) |_| w.step();
        h.* = w.hash();
        try testing.expect(w.destroyed.items.len > 0);
    }
    try testing.expectEqual(hashes[0], hashes[1]);
}

test "economy: build a freighter, mine a moon, unload at the station" {
    const freighter: ObjectType = .{ .odf = "freighter", .kind = .ship, .max_health = 100, .build_time = 3, .costs = .{ .dilithium = 150, .crew = 10 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 }, .miner = .{ .capacity = .{ 100, 0, 0, 0 } } };
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    // Put the hand-made freighter type in the table under its name.
    try table.map.put(table.arena.allocator(), "freighter", @constCast(&freighter));

    const items = [_][]const u8{"freighter"};
    const station: ObjectType = .{ .odf = "station", .kind = .mining, .max_health = 1000, .build_items = &items, .dock_rates = .{ 20, 0, 0, 0 } };
    const moon: ObjectType = .{ .odf = "moon", .kind = .other, .resource = .{ .amounts = .{ 1000, 0, 0, 0 }, .mining_rate = 25, .infinite = false } };
    // The moon sits far below the grid, as on the real maps.

    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    w.setStartingResources(.{ .dilithium = 200, .crew = 100 });
    const st = try w.spawn(.{ .id = 0, .odf = "station", .label = "s", .team = 1, .position = .{ 0, 0, 0 }, .heading = 0, .movement = .{}, .object_type = &station, .health = 1000 });
    const mn = try w.spawn(.{ .id = 0, .odf = "moon", .label = "m", .team = 0, .position = .{ 0, -600, 1500 }, .heading = 0, .movement = .{}, .object_type = &moon, .left = .{ 1000, 0, 0, 0 } });

    try w.queueBuild(&table, st, "freighter");
    // Paid when it starts (Producer::StartBuild), on the next step.
    try testing.expectEqual(@as(f32, 200), w.teams[1].dilithium);
    try testing.expectError(error.NotBuildable, w.queueBuild(&table, st, "other"));
    w.step();
    try testing.expectEqual(@as(f32, 50), w.teams[1].dilithium);

    for (0..30) |_| w.step();
    try testing.expectEqual(@as(usize, 3), w.entities.items.len);
    // A player's new freighter waits for orders (only a computer
    // player's mines by itself: CraftProcess::Stop).
    for (0..100) |_| w.step();
    const fr = w.entities.items[2];
    try testing.expectEqual(MineState.off, fr.mine_state);
    try testing.expect(fr.goal == null);
    w.orderMine(fr.id, null);
    try testing.expectEqual(MineState.to_moon, w.entities.items[2].mine_state);

    // While mining it circles the moon inside its reach.
    var saw_mining = false;
    for (0..2000) |_| {
        w.step();
        const f = w.entities.items[2];
        if (f.mine_state == .mining) {
            const d = World.distance(f.position, w.get(mn).?.position);
            if (saw_mining) try testing.expect(d < 400 and d > 200);
            saw_mining = true;
            if (f.speed == 0) return error.TestUnexpectedResult;
        }
        if (f.mine_state == .unloading) {
            // Inside the station, at its dock point.
            const sp = w.unloadDock(w.get(st).?).at;
            try testing.expect(f.dock_stage == 2 and World.distance(f.position, sp) < 1);
            break;
        }
    }
    try testing.expect(saw_mining);

    // Two full trips: at least 200 dilithium delivered.
    var ticks: usize = 0;
    while (w.teams[1].dilithium < 250 and ticks < 5000) : (ticks += 1) w.step();
    try testing.expect(ticks < 5000);
    try testing.expect(w.get(mn).?.left[0] <= 800);
}

test "a colony without colonists is lost (Planet::NeutralizePlanet)" {
    const planet: ObjectType = .{ .odf = "pl", .kind = .planet, .radius = 100, .max_health = 1000, .max_crew = 100 };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const p = try w.spawn(makeEntity(&planet, 0, .{ 0, 0, 0 }, 0, "p"));
    w.get(p).?.colonized_by = 3;
    w.get(p).?.crew = 5;
    w.step();
    try testing.expectEqual(@as(i32, 3), w.get(p).?.colonized_by);
    w.get(p).?.crew = 0;
    w.step();
    try testing.expectEqual(@as(i32, -1), w.get(p).?.colonized_by);
    var lost = false;
    for (w.announcements.items) |an| if (an.topic == .ColonyLost and an.team == 3) {
        lost = true;
    };
    try testing.expect(lost);
}

test "computer recyclers even out dilithium and metal (AIRecycleResources)" {
    const rec: ObjectType = .{ .odf = "rec", .kind = .shipyard, .max_health = 100, .recycler = true, .recycle_exchange_rate = 0.5 };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    _ = try w.spawn(makeEntity(&rec, 2, .{ 0, 0, 0 }, 0, "r"));
    _ = try w.spawn(makeEntity(&rec, 1, .{ 500, 0, 0 }, 0, "p"));
    w.ai[2] = .{};
    w.ai_paused = true;
    w.teams[2].metal = 2000;
    w.teams[2].dilithium = 50;
    w.teams[1].metal = 2000;
    w.teams[1].dilithium = 50;
    w.step();
    // 100 dilithium for 200 metal; the human player's recycler waits.
    try testing.expectEqual(@as(f32, 150), w.teams[2].dilithium);
    try testing.expectEqual(@as(f32, 1800), w.teams[2].metal);
    try testing.expectEqual(@as(f32, 50), w.teams[1].dilithium);
    for (0..20) |_| w.step();
    // It stops once metal is no longer over five times dilithium.
    try testing.expect(w.teams[2].metal / w.teams[2].dilithium <= 5);
    try testing.expect(w.teams[2].metal > 1000);
}

test "hit chance: speed-weighted modifiers; targets that cannot move are always hit" {
    const w: types.Weapon = .{ .odf = "w", .hit_chance = 0.5, .shooter_moving_modifier = -0.4, .shooter_stopped_modifier = 0.2, .target_moving_modifier = 0.1, .target_stopped_modifier = 0.3 };
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 1 } };
    const base: ObjectType = .{ .odf = "base", .kind = .starbase, .max_health = 100 };
    var a = makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a");
    var b = makeEntity(&ship, 2, .{ 0, 0, 0 }, 0, "b");
    const c = makeEntity(&base, 2, .{ 0, 0, 0 }, 0, "c");
    // Both stopped: 0.5 + 0.2 + 0.3.
    try testing.expectApproxEqAbs(@as(f32, 1.0), World.hitChance(&w, &a, &b), 1e-5);
    // Shooter at half speed, target at full: 0.5 + (-0.2 + 0.1) + 0.1.
    a.speed = 50;
    b.speed = 100;
    try testing.expectApproxEqAbs(@as(f32, 0.5), World.hitChance(&w, &a, &b), 1e-5);
    try testing.expect(World.hitChance(&w, &a, &c) >= 1);
}

test "depletion: said once, when a take empties the resource or starts its trickle" {
    const plain: types.Resource = .{ .amounts = .{ 100, 0, 0, 0 }, .mining_rate = 25, .infinite = false };
    try testing.expect(World.justDepleted(plain, 10, 0));
    try testing.expect(!World.justDepleted(plain, 30, 5));
    try testing.expect(!World.justDepleted(plain, 0, 0));
    const trickle: types.Resource = .{ .amounts = .{ 0, 0, 100, 0 }, .mining_rate = 25, .infinite = false, .trickle_amount = 20, .trickle_fraction = 0.2 };
    try testing.expect(World.justDepleted(trickle, 30, 15));
    try testing.expect(!World.justDepleted(trickle, 20, 20));
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const fr: Entity = .{ .id = 7, .odf = "f", .label = "f", .team = 2, .position = .{ 1, 2, 3 }, .heading = 0, .movement = .{} };
    w.sayDepleted(.dilithium, &fr);
    w.sayDepleted(.latinum, &fr);
    w.sayDepleted(.metal, &fr);
    w.sayDepleted(.biomatter, &fr);
    try testing.expectEqual(@as(usize, 3), w.announcements.items.len);
    try testing.expectEqual(Topic.MoonDepleted, w.announcements.items[0].topic);
    try testing.expectEqual(Topic.LatinumNebulaDepleted, w.announcements.items[1].topic);
    try testing.expectEqual(Topic.PlanetDepleted, w.announcements.items[2].topic);
    try testing.expectEqual(@as(i32, 2), w.announcements.items[0].team);
}

test "techPossible: -1 blocks dependants, -2 does not" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree: tt.TechTree = .{};
    try tt.parse(arena, &tree, "t.tt", "gone.odf -1\nsoft.odf -2\na.odf 1 gone.odf\nb.odf 1 soft.odf\nc.odf 1 a.odf\nd.odf 1 b.odf\n", null);
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.tech = &tree;
    try testing.expect(!w.techPossible(1, "gone"));
    try testing.expect(!w.techPossible(1, "soft"));
    try testing.expect(!w.techPossible(1, "a"));
    try testing.expect(!w.techPossible(1, "c"));
    try testing.expect(w.techPossible(1, "b"));
    try testing.expect(w.techPossible(1, "d"));
    try testing.expect(w.techPossible(1, "unlisted"));
}

test "techNeeds: what is still missing, depth first, once each" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree: tt.TechTree = .{};
    // top needs yard (built) and lab; lab needs base (built) and mine;
    // mine needs base (built) only; top also needs mine again.
    try tt.parse(arena, &tree, "t.tt", "base.odf 0\nyard.odf 1 base.odf\nmine.odf 1 base.odf\nlab.odf 2 base.odf mine.odf\ntop.odf 3 yard.odf lab.odf mine.odf\n", null);
    const st: ObjectType = .{ .odf = "base", .kind = .station, .max_health = 10 };
    const yt: ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 10 };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.tech = &tree;
    _ = try w.spawn(makeEntity(&st, 1, .{ 0, 0, 0 }, 0, "base"));
    _ = try w.spawn(makeEntity(&yt, 1, .{ 500, 0, 0 }, 0, "yard"));
    var out: [8][]const u8 = undefined;
    // lab is not available: listed and expanded; mine is available: listed
    // only; mine again: once.
    const n = w.techNeeds(1, "top", &out);
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqualStrings("lab.odf", out[0]);
    try testing.expectEqualStrings("mine.odf", out[1]);
    // Available itself: nothing.
    try testing.expectEqual(@as(usize, 0), w.techNeeds(1, "mine", &out));
}

test "economy details: tech requirements, crew growth, officers, latinum" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree: tt.TechTree = .{};
    try tt.parse(arena, &tree, "t.tt", "yard.odf 1 base.odf\nbanned.odf -1\n", null);

    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    const freighter: ObjectType = .{ .odf = "fr", .kind = .ship, .max_health = 100, .costs = .{ .officers = 2 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 }, .miner = .{ .capacity = .{ 100, 50, 0, 0 } } };
    const yard: ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 100 };
    const banned: ObjectType = .{ .odf = "banned", .kind = .ship, .max_health = 100 };
    for ([_]*const ObjectType{ &freighter, &yard, &banned }) |t| try table.map.put(table.arena.allocator(), t.odf, @constCast(t));
    const items = [_][]const u8{ "yard", "banned", "fr" };
    const base: ObjectType = .{ .odf = "base", .kind = .starbase, .class_kind = .starbase, .max_health = 1000, .build_items = &items, .max_crew = 1000, .crew_gain = 200, .dock_rates = .{ 0, 25, 0, 0 } };
    const nebula: ObjectType = .{ .odf = "lat", .kind = .other, .resource = .{ .amounts = .{ 0, 500, 0, 0 }, .mining_rate = 25, .infinite = false } };

    var w = World.init(testing.allocator, 2);
    defer w.deinit();
    w.tech = &tree;
    w.setStartingResources(.{ .crew = 100, .officers = 10 });
    // Without a base: the yard is locked; banned is never possible.
    const yard_holder = try w.spawn(makeEntity(&base, 1, .{ 0, 0, 0 }, 0, "b"));
    try testing.expect(w.techAllows(1, "yard"));
    try testing.expect(!w.techAllows(2, "yard.odf"));
    try testing.expectError(error.NotBuildable, w.queueBuild(&table, yard_holder, "banned"));
    try testing.expect(w.techPossible(1, "yard"));
    try testing.expect(!w.techPossible(1, "banned.odf"));

    // Crew grows by 4/s for as long as the starbase stands, up to the
    // capacity: 250 to start with plus the base's maxCrewGain of 200.
    for (0..100) |_| w.step();
    try testing.expectApproxEqAbs(@as(f32, 140), w.teams[1].crew, 0.01);
    for (0..1000) |_| w.step();
    try testing.expectApproxEqAbs(@as(f32, 450), w.teams[1].crew, 0.01);
    // Without the starbase the capacity drops back and nothing grows.
    w.get(yard_holder).?.alive = false;
    try testing.expectApproxEqAbs(@as(f32, 250), w.crewCapacity()[1], 0.01);
    w.get(yard_holder).?.alive = true;

    // Latinum: mined from the nebula, unloaded at the base.
    const neb = try w.spawn(makeEntity(&nebula, 0, .{ 0, 0, 800 }, 0, "n"));
    const f = try w.spawn(makeEntity(&freighter, 1, .{ 0, 0, 400 }, 0, "f"));
    w.orderMine(f, neb);
    var ticks: usize = 0;
    while (w.teams[1].latinum < 50 and ticks < 3000) : (ticks += 1) w.step();
    try testing.expect(w.teams[1].latinum >= 50);

    // Officers are a cap: the freighter uses 2 of 10 while it exists
    // (spawned units count too), and a destroyed unit's come back.
    w.updateOfficers();
    try testing.expectEqual(@as(f32, 2), w.officers_used[1]);
    try testing.expectEqual(@as(f32, 8), w.teams[1].officers);
    w.applyDamage(w.get(f).?, 1000, .{ .ignore_shield = true });
    w.get(f).?.health = 0;
    w.applyDamage(w.get(f).?, 1, .{ .ignore_shield = true });
    try testing.expect(!w.get(f).?.alive);
    w.updateOfficers();
    try testing.expectEqual(@as(f32, 10), w.teams[1].officers);
    try testing.expectEqual(@as(f32, 10), w.officer_limit[1]);
}

test "species 8472 and metal: transmuter, planet biomatter, orbital station" {
    const collector: ObjectType = .{ .odf = "col", .kind = .ship, .max_health = 100, .radius = 20, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 }, .miner = .{ .capacity = .{ 150, 75, 0, 150 } } };
    // Transmuter: takes everything, dilithium becomes biomatter at 0.5.
    const transmuter: ObjectType = .{ .odf = "tm", .kind = .mining, .max_health = 100, .dock_rates = .{ 15, 15, 15, 15 }, .conversion = .{ 0.5, 0.5, 0.5, 0 } };
    const moon: ObjectType = .{ .odf = "moon", .kind = .other, .resource = .{ .amounts = .{ 1000, 0, 0, 0 }, .mining_rate = 25, .infinite = false } };
    const planet: ObjectType = .{ .odf = "pm", .kind = .planet, .radius = 200, .resource = .{ .amounts = .{ 0, 0, 100, 1000 }, .mining_rate = 10, .infinite = false, .trickle_fraction = 0.2, .trickle_amount = 20 } };
    const orbital: ObjectType = .{ .odf = "orb", .kind = .station, .max_health = 100, .orbital_multiplier = 0.5 };

    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    _ = try w.spawn(makeEntity(&transmuter, 1, .{ 0, 0, 0 }, 0, "t"));
    const mn = try w.spawn(makeEntity(&moon, 0, .{ 0, 0, 1200 }, 0, "m"));
    const pl = try w.spawn(makeEntity(&planet, 0, .{ 3000, 0, 0 }, 0, "p"));
    const c = try w.spawn(makeEntity(&collector, 1, .{ 0, 0, 500 }, 0, "c"));
    try w.buildNav();
    w.orderMine(c, mn);
    var ticks: usize = 0;
    while (w.teams[1].biomatter < 75 and ticks < 3000) : (ticks += 1) w.step();
    try testing.expectEqual(@as(f32, 0), w.teams[1].dilithium); // all converted
    try testing.expect(w.teams[1].biomatter >= 75);

    // Biomatter straight from the planet (no conversion).
    w.orderMine(c, pl);
    const before = w.teams[1].biomatter;
    ticks = 0;
    while (w.teams[1].biomatter < before + 150 and ticks < 6000) : (ticks += 1) w.step();
    try testing.expect(w.teams[1].biomatter >= before + 150);
    try testing.expect(w.get(pl).?.left[3] < 1000);

    // An orbital station by the planet extracts metal, then trickles.
    _ = try w.spawn(makeEntity(&orbital, 2, .{ 3300, 0, 0 }, 0, "o"));
    // 10 x miningMultiplier 0.5 = 5/s: the 80 above the trickle amount
    // are gone within 17 s, and the 20 stay.
    for (0..170) |_| w.step();
    try testing.expectEqual(@as(f32, 20), w.get(pl).?.left[2]);
    const metal = w.teams[2].metal;
    try testing.expect(metal >= 80);
    // Then the trickle: 10 x 0.2 x 0.5 = 1/s.
    for (0..10) |_| w.step();
    try testing.expectApproxEqAbs(metal + 1, w.teams[2].metal, 0.01);
}

test "construction ship places and builds a station" {
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    const station: ObjectType = .{ .odf = "station", .kind = .mining, .max_health = 1000, .build_time = 5, .costs = .{ .metal = 400 }, .dock_rates = .{ 20, 0, 0, 0 } };
    try table.map.put(table.arena.allocator(), "station", @constCast(&station));
    const items = [_][]const u8{"station"};
    const constructor: ObjectType = .{ .odf = "constructor", .kind = .ship, .max_health = 100, .build_items = &items, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };

    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    w.setStartingResources(.{ .metal = 500 });
    const c = try w.spawn(.{ .id = 0, .odf = "constructor", .label = "c", .team = 1, .position = .{ 0, 0, 0 }, .heading = 0, .movement = constructor.movement, .object_type = &constructor, .health = 100 });

    // Paid on arrival at the site (ConstructionRig::StartBuild), so a
    // cancelled order costs nothing.
    try w.orderConstruct(&table, c, "station", .{ 0, 0, 1000 });
    try testing.expectEqual(@as(f32, 500), w.teams[1].metal);
    try testing.expectError(error.Busy, w.orderConstruct(&table, c, "station", .{ 0, 0, 1000 }));
    w.order(c, .{ 0, 0, 10 });
    try testing.expectEqual(@as(f32, 500), w.teams[1].metal);

    try w.orderConstruct(&table, c, "station", .{ 0, 0, 1000 });
    var ticks: usize = 0;
    while (w.entities.items.len < 2 and ticks < 500) : (ticks += 1) w.step();
    try testing.expectEqual(@as(usize, 2), w.entities.items.len);
    const sid = w.entities.items[1].id;
    try testing.expect(!w.get(sid).?.complete());
    try testing.expectEqual(sid, w.get(c).?.job.?.station.?);
    // Unfinished: not a dock, no build queue.
    try testing.expectError(error.NotABuilder, w.queueBuild(&table, sid, "station"));
    for (0..60) |_| w.step();
    try testing.expect(w.get(sid).?.complete());
    try testing.expectEqual(@as(f32, 1000), w.get(sid).?.health);
    try testing.expect(w.get(c).?.job == null);
    // Ordering after placement does not refund.
    try testing.expectEqual(@as(f32, 100), w.teams[1].metal);
}

test "planet bases go into orbit of the planet clicked and circle it" {
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    const base: ObjectType = .{ .odf = "pbase", .kind = .station, .max_health = 100, .build_time = 1, .planet_base = true, .orbit_time = 10 };
    try table.map.put(table.arena.allocator(), "pbase", @constCast(&base));
    const items = [_][]const u8{"pbase"};
    const constructor: ObjectType = .{ .odf = "constructor", .kind = .ship, .max_health = 100, .build_items = &items, .movement = .{ .max_speed = 300, .accel = 1, .turn_rate = 3 } };
    const rock: ObjectType = .{ .odf = "rock", .kind = .planet, .radius = 200, .resource = .{ .amounts = .{ 0, 0, 1000, 0 }, .mining_rate = 1, .infinite = false } };
    const dead: ObjectType = .{ .odf = "dead", .kind = .planet, .radius = 200 };

    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    w.setStartingResources(.{ .metal = 5000 });
    const planet = try w.spawn(makeEntity(&rock, -1, .{ 0, 0, 0 }, 0, "p"));
    _ = try w.spawn(makeEntity(&dead, -1, .{ 5000, 0, 0 }, 0, "q"));
    const c = try w.spawn(.{ .id = 0, .odf = "constructor", .label = "c", .team = 1, .position = .{ 0, 0, -600 }, .heading = 0, .movement = constructor.movement, .object_type = &constructor, .health = 100 });
    const c2 = try w.spawn(.{ .id = 0, .odf = "constructor", .label = "c2", .team = 1, .position = .{ 0, 0, -600 }, .heading = 0, .movement = constructor.movement, .object_type = &constructor, .health = 100 });

    // Off any planet, and on a planet without metal: refused.
    try testing.expect(w.planetBaseSite(.{ 2000, 0, 0 }, .{ 0, 0, -600 }) == null);
    try testing.expect(!w.planetBaseSite(.{ 5000, 0, 100 }, .{ 0, 0, -600 }).?.ok);
    try testing.expectError(error.NotBuildable, w.orderConstruct(&table, c, "pbase", .{ 2000, 0, 0 }));

    // Wherever on the planet the click is, the base goes on the side
    // facing the construction ship (south): 75 beyond its radius.
    try w.orderConstruct(&table, c, "pbase", .{ 60, 0, 120 });
    const j = w.get(c).?.job.?;
    try testing.expectApproxEqAbs(@as(f32, -275), j.site[2], 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0), j.site[0], 0.01);
    // A planet takes one base, also while the first is on its way.
    try testing.expectError(error.NotBuildable, w.orderConstruct(&table, c2, "pbase", .{ 0, 0, 50 }));

    var ticks: usize = 0;
    while (ticks < 400) : (ticks += 1) {
        w.step();
        if (w.get(c).?.job == null) break;
    }
    var sid: u32 = 0;
    for (w.entities.items) |e| if (std.mem.eql(u8, e.odf, "pbase")) {
        sid = e.id;
    };
    const st = w.get(sid).?;
    try testing.expect(st.complete());
    try testing.expectEqual(planet, st.orbit.?.planet);
    // It keeps 275 from the centre and moves round.
    const a0 = st.orbit.?.angle;
    for (0..25) |_| w.step();
    const s2 = w.get(sid).?;
    try testing.expectApproxEqAbs(@as(f32, 275), @sqrt(s2.position[0] * s2.position[0] + s2.position[2] * s2.position[2]), 0.1);
    try testing.expect(s2.orbit.?.angle != a0);
    try testing.expectApproxEqAbs(s2.orbit.?.angle, s2.heading, 1e-5);
}

test "ships path around a wall and warp on long moves" {
    const field: ObjectType = .{ .odf = "field", .kind = .asteroid, .field_radius = 150 };
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .radius = 30, .movement = .{ .max_speed = 100, .warp_speed = 400, .accel = 1, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    for (0..11) |i| _ = try w.spawn(makeEntity(&field, 0, .{ 0, 0, @as(f32, @floatFromInt(i)) * 200 - 1000 }, 0, "f"));
    const id = try w.spawn(makeEntity(&ship, 1, .{ -3000, 0, 0 }, std.math.pi / 2.0, "s"));
    try w.buildNav();
    w.orderWarp(id, .{ 3000, 0, 0 });
    var warped = false;
    var ticks: usize = 0;
    while (w.get(id).?.goal != null and ticks < 3000) : (ticks += 1) {
        w.step();
        const e = w.get(id).?;
        warped = warped or e.warping;
        // Never inside the wall.
        for (w.entities.items[0..11]) |f| try testing.expect(World.distance(e.position, f.position) > 150);
    }
    try testing.expect(ticks < 3000);
    try testing.expect(warped);
    try testing.expect(World.distance(w.get(id).?.position, .{ 3000, 0, 0 }) < 5);
}

test "warp is suppressed near planets, black holes, in slowing nebulae and with weak engines" {
    const planet: ObjectType = .{ .odf = "planet", .kind = .planet, .radius = 100 };
    const hole: ObjectType = .{ .odf = "hole", .kind = .black_hole, .event_radius = 70, .gravity_radius = 450 };
    const mutara: ObjectType = .{ .odf = "neb", .kind = .nebula, .effect_radius = 300, .nebula = .{ .max_speed_fraction = 0.4 } };
    const plain: ObjectType = .{ .odf = "neb2", .kind = .nebula, .effect_radius = 300, .nebula = .{ .speed_limit = -1 } };
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .radius = 30, .subsystems = .{ 10, 10, 10, 10, 10 }, .movement = .{ .max_speed = 100, .warp_speed = 400, .accel = 1, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    _ = try w.spawn(makeEntity(&planet, 0, .{ 0, 0, 0 }, 0, "p"));
    _ = try w.spawn(makeEntity(&hole, 0, .{ 5000, 0, 0 }, 0, "h"));
    _ = try w.spawn(makeEntity(&mutara, 0, .{ 0, 0, 5000 }, 0, "n"));
    _ = try w.spawn(makeEntity(&plain, 0, .{ 5000, 0, 5000 }, 0, "n2"));
    const id = try w.spawn(makeEntity(&ship, 1, .{ 2500, 0, 2500 }, 0, "s"));
    try w.buildNav();
    const Case = struct { at: [3]f32, suppressed: bool };
    const cases = [_]Case{
        .{ .at = .{ 2500, 0, 2500 }, .suppressed = false },
        // Planet: 5 x radius plus the ship's own.
        .{ .at = .{ 520, 0, 0 }, .suppressed = true },
        .{ .at = .{ 540, 0, 0 }, .suppressed = false },
        // Black hole without size data: its GravityRadius.
        .{ .at = .{ 5470, 0, 0 }, .suppressed = true },
        // A nebula limiting speed below impulse; one that does not.
        .{ .at = .{ 100, 0, 5000 }, .suppressed = true },
        .{ .at = .{ 5100, 0, 5000 }, .suppressed = false },
    };
    for (cases) |c| {
        w.get(id).?.position = c.at;
        w.step();
        const e = w.get(id).?;
        try testing.expectEqual(c.suppressed, w.warpSuppressed(e));
        // In the slowing nebula the ship is held to 40% of its impulse speed.
        if (c.at[0] == 100) try testing.expectApproxEqAbs(@as(f32, 40), e.nebula_speed_limit, 0.01);
    }
    // Damaged engines (below 60%) keep it out of warp anywhere.
    const e = w.get(id).?;
    e.position = .{ 2500, 0, 2500 };
    e.systems[0] = 5;
    try testing.expect(w.warpSuppressed(e));
}

test "a looping route goes round its points again" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .radius = 20, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const id = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "s"));
    const pts = [_][3]f32{ .{ 0, 0, 0 }, .{ 600, 0, 0 }, .{ 600, 0, 600 } };
    w.orderRouteLoop(id, &pts);
    try testing.expectEqual(Duty.route, w.get(id).?.duty);
    var seen = [_]bool{ false, false, false };
    var back_at_start = false;
    for (0..600) |_| {
        w.step();
        const e = w.get(id).?;
        for (pts, 0..) |p, i| if (World.distance(e.position, p) < 60) {
            seen[i] = true;
        };
        if (seen[2] and World.distance(e.position, pts[0]) < 60) back_at_start = true;
    }
    try testing.expect(seen[1] and seen[2] and back_at_start);
    try testing.expectEqual(Duty.route, w.get(id).?.duty);
}

test "a move order to a height climbs to it" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .radius = 20, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.bounds = .{ .{ -2000, -1000, -2000 }, .{ 2000, 1000, 2000 } };
    const id = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "s"));
    try w.buildNav();
    w.order(id, .{ 800, 300, 0 });
    for (0..400) |_| w.step();
    const e = w.get(id).?;
    try testing.expectApproxEqAbs(@as(f32, 300), e.position[1], 1);
    try testing.expectApproxEqAbs(@as(f32, 800), e.position[0], 5);
}

test "a plain move does not warp" {
    const field: ObjectType = .{ .odf = "field", .kind = .asteroid, .field_radius = 150 };
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .radius = 30, .movement = .{ .max_speed = 100, .warp_speed = 400, .accel = 1, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    for (0..11) |i| _ = try w.spawn(makeEntity(&field, 0, .{ 0, 0, @as(f32, @floatFromInt(i)) * 200 - 1000 }, 0, "f"));
    const id = try w.spawn(makeEntity(&ship, 1, .{ -3000, 0, 0 }, std.math.pi / 2.0, "s"));
    try w.buildNav();
    w.order(id, .{ 3000, 0, 0 });
    var warped = false;
    var ticks: usize = 0;
    while (w.get(id).?.goal != null and ticks < 3000) : (ticks += 1) {
        w.step();
        const e = w.get(id).?;
        warped = warped or e.warping;
        // Never inside the wall.
        for (w.entities.items[0..11]) |f| try testing.expect(World.distance(e.position, f.position) > 150);
    }
    try testing.expect(!warped);
    try testing.expect(World.distance(w.get(id).?.position, .{ 3000, 0, 0 }) < 5);
}

test "nebulae: shields off, weapons off, damage, metaphasic recharge" {
    const cerulean: ObjectType = .{ .odf = "neb", .kind = .nebula, .effect_radius = 300, .nebula = .{ .nebula_type = 5, .disable_weapons = true, .disable_shields = true } };
    const metreon: ObjectType = .{ .odf = "neb2", .kind = .nebula, .effect_radius = 300, .nebula = .{ .nebula_type = 2, .damage = 25 } };
    const metaphasic: ObjectType = .{ .odf = "neb3", .kind = .nebula, .effect_radius = 300, .nebula = .{ .nebula_type = 4, .regen = 15 } };
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .radius = 20, .movement = .{ .max_speed = 100 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    _ = try w.spawn(makeEntity(&cerulean, 0, .{ 0, 0, 0 }, 0, "n"));
    _ = try w.spawn(makeEntity(&metreon, 0, .{ 3000, 0, 0 }, 0, "n"));
    _ = try w.spawn(makeEntity(&metaphasic, 0, .{ 6000, 0, 0 }, 0, "n"));
    const a = try w.spawn(makeEntity(&ship, 1, .{ 100, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 1, .{ 3100, 0, 0 }, 0, "b"));
    const c = try w.spawn(makeEntity(&ship, 1, .{ 6100, 0, 0 }, 0, "c"));
    try w.buildNav();
    w.get(c).?.shields = 10;
    for (0..10) |_| w.step();
    try testing.expectEqual(@as(f32, 0), w.get(a).?.shields);
    try testing.expect(!w.get(a).?.canFire());
    try testing.expect(w.get(b).?.shields < 85); // 25/s, 80% into the shields
    try testing.expect(w.get(c).?.shields > 10);
}

test "black hole generator: the ship goes, the hole grows, harms craft inside, and closes" {
    const specials = [_]types.Special{
        .{ .odf = "bh", .kind = .black_hole, .cost = 10, .range = 200, .weapon = .{ .odf = "bh", .ordnance = .{ .damage = 100 } }, .black_hole = .{ .radius = 20, .initial_scale = 0.05, .max_scale = 10, .expansion_time = 2, .retraction_time = 1 } },
    };
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 1000, .max_special_energy = 100, .specials = &specials, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const near = try w.spawn(makeEntity(&ship, 2, .{ 150, 50, 0 }, 0, "near"));
    const far = try w.spawn(makeEntity(&ship, 2, .{ 400, 0, 0 }, 0, "far"));
    w.get(a).?.special_energy = 100;
    try w.useSpecial(a, 0, null);
    try testing.expect(!w.get(a).?.alive);
    try testing.expectEqual(@as(usize, 1), w.black_holes.items.len);
    // Grows to radius 200 in 2 s, so `near` (150 off on the map plane)
    // is inside from about 1.5 s; `far` never is.
    const full = w.get(near).?.shields;
    for (0..tick_rate) |_| w.step();
    try testing.expectEqual(full, w.get(near).?.shields);
    for (0..2 * tick_rate) |_| w.step();
    try testing.expect(w.get(near).?.shields < full);
    try testing.expectEqual(full, w.get(far).?.shields);
    // Shrinks back over 1 s and is gone.
    for (0..2 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(usize, 0), w.black_holes.items.len);
}

test "temporal displacement freezes enemy craft near the point, not friends" {
    const specials = [_]types.Special{
        .{ .odf = "tempor", .kind = .temporal, .cost = 10, .range = 99999, .need_target = true, .target_location = true, .value = 300, .duration = 5 },
    };
    const gun: types.Weapon = .{ .odf = "gun", .range = 2000, .shot_delay = 1, .ordnance = .{ .damage = 1, .speed = 1e6 } };
    const guns = [_]types.Weapon{gun};
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .max_special_energy = 100, .specials = &specials, .weapons = &guns, .movement = .{ .max_speed = 100, .accel = 5, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const friend = try w.spawn(makeEntity(&ship, 1, .{ 1000, 0, 100 }, 0, "f"));
    const foe = try w.spawn(makeEntity(&ship, 2, .{ 1100, 80, 0 }, 0, "e"));
    const far = try w.spawn(makeEntity(&ship, 2, .{ 1600, 0, 0 }, 0, "x"));
    w.get(a).?.special_energy = 100;
    try w.useSpecialAt(a, 0, null, .{ 1000, 0, 0 });
    try testing.expect(w.get(foe).?.paused > 0);
    try testing.expectEqual(@as(f32, 0), w.get(friend).?.paused);
    try testing.expectEqual(@as(f32, 0), w.get(far).?.paused);
    // Frozen: an order does nothing and it does not fire.
    w.order(foe, .{ 1100, 0, 1000 });
    for (0..2 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(f32, 0), w.get(foe).?.position[2]);
    try testing.expect(!w.get(foe).?.canFire());
    for (0..4 * tick_rate) |_| w.step();
    try testing.expect(w.get(foe).?.paused <= 0);
    try testing.expectEqual(@as(usize, 0), w.temporals.items.len);
}

test "effect specials: disable at a target, area take-over, drain, invincible" {
    const specials = [_]types.Special{
        .{ .odf = "jam", .kind = .effect, .range = 500, .need_target = true, .fx = .{ .effect = .disable, .system = 1, .duration = 5 } },
        .{ .odf = "over", .kind = .effect, .range = 300, .fx = .{ .effect = .take_over, .duration = 3 }, .area = .{ .condition = 2, .range = 300 } },
        .{ .odf = "bore", .kind = .effect, .range = 500, .need_target = true, .fx = .{ .effect = .vampire, .system = 7, .rate = 10, .duration = 2 } },
        .{ .odf = "remod", .kind = .effect, .range = 500, .need_target = true, .fx = .{ .effect = .invincible, .duration = 4 } },
    };
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .max_crew = 100, .costs = .{ .crew = 100 }, .specials = &specials, .movement = .{ .max_speed = 100, .accel = 5, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 2, .{ 200, 0, 0 }, 0, "b"));
    const c = try w.spawn(makeEntity(&ship, 2, .{ 2000, 0, 0 }, 0, "c"));
    const friend = try w.spawn(makeEntity(&ship, 1, .{ -200, 0, 0 }, 0, "f"));
    w.get(a).?.crew = 50;
    try w.useSpecial(a, 0, b);
    try testing.expect(w.get(b).?.disabled(.weapons));
    try testing.expect(!w.get(b).?.canFire());
    try w.useSpecial(a, 1, null);
    try testing.expectEqual(@as(i32, 1), w.get(b).?.team);
    try testing.expectEqual(@as(i32, 2), w.get(c).?.team);
    try testing.expectEqual(@as(i32, 1), w.get(friend).?.team);
    for (0..4 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(i32, 2), w.get(b).?.team);
    try w.useSpecial(a, 2, b);
    for (0..3 * tick_rate) |_| w.step();
    try testing.expectApproxEqAbs(@as(f32, 70), w.get(a).?.crew, 1);
    try w.useSpecial(a, 3, b);
    const before = w.get(b).?.health;
    w.applyDamage(w.get(b).?, 50, .{});
    try testing.expectEqual(before, w.get(b).?.health);
    for (0..5 * tick_rate) |_| w.step();
    try testing.expect(!w.get(b).?.disabled(.weapons));
}

test "toggle and self specials: reflect, mine, transwarp" {
    const specials = [_]types.Special{
        .{ .odf = "refl", .kind = .effect, .cost = 10, .fx = .{ .effect = .toggle, .toggle = .reflect, .a = 0.5, .b = 1 } },
        .{ .odf = "mine", .kind = .effect, .fx = .{ .effect = .mine, .radius = 50, .amount = 0.5, .duration = 100 } },
        .{ .odf = "warp", .kind = .effect, .range = 99999, .need_target = true, .target_location = true, .fx = .{ .effect = .teleport } },
    };
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .max_special_energy = 100, .specials = &specials, .movement = .{ .max_speed = 100, .accel = 5, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 2, .{ 300, 0, 0 }, 0, "b"));
    w.get(a).?.special_energy = 100;
    w.get(a).?.shields = 0;
    w.get(b).?.shields = 0;
    try w.useSpecial(a, 0, null);
    try testing.expect(w.get(a).?.toggles & 1 != 0);
    w.hit_by = b;
    w.applyDamage(w.get(a).?, 40, .{});
    w.hit_by = null;
    try testing.expectApproxEqAbs(@as(f32, 80), w.get(a).?.health, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 80), w.get(b).?.health, 0.01);
    try w.useSpecial(a, 0, null);
    try testing.expectEqual(@as(u8, 0), w.get(a).?.toggles);
    try w.useSpecial(a, 1, null);
    try testing.expectEqual(@as(usize, 1), w.mines.items.len);
    w.get(b).?.position = .{ 20, 0, 0 };
    w.step();
    try testing.expect(w.get(b).?.slow_timer > 0);
    try testing.expectEqual(@as(usize, 0), w.mines.items.len);
    try w.useSpecialAt(a, 2, null, .{ 5000, 0, 2000 });
    try testing.expectEqual(@as(f32, 5000), w.get(a).?.position[0]);
}

test "toggles drain while on; effect torpedoes fly and point defense stops them" {
    const specials = [_]types.Special{
        .{ .odf = "aura", .kind = .effect, .cost = 50, .range = 500, .fx = .{ .effect = .toggle, .toggle = .weapon_enhance, .period = 1, .a = 2, .b = 1, .radius = 500 } },
        .{ .odf = "jam", .kind = .effect, .range = 2000, .speed = 200, .need_target = true, .weapon = .{ .odf = "jam", .ordnance = .{ .life_span = 20 } }, .fx = .{ .effect = .disable, .system = 1, .duration = 5 } },
        .{ .odf = "pdl", .kind = .effect, .cost = 1, .range = 300, .cooldown = 1, .fx = .{ .effect = .toggle, .toggle = .point_defense } },
    };
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .max_special_energy = 1000, .specials = &specials, .movement = .{ .max_speed = 100, .accel = 5, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 2, .{ 1000, 0, 0 }, 0, "b"));
    w.get(a).?.special_energy = 120;
    try w.useSpecial(a, 0, null);
    try testing.expectEqual(@as(f32, 120), w.get(a).?.special_energy);
    for (0..3 * tick_rate) |_| w.step();
    // 50 a second: off once it runs out.
    try testing.expectEqual(@as(u8, 0), w.get(a).?.toggles);
    w.get(a).?.special_energy = 1000;
    for (&w.get(a).?.special_cooldowns) |*c| c.* = 0;
    try w.useSpecial(a, 1, b);
    try testing.expect(!w.get(b).?.disabled(.weapons));
    try testing.expectEqual(@as(usize, 1), w.special_shots.items.len);
    w.get(b).?.special_energy = 1000;
    try w.useSpecial(b, 2, null);
    for (0..8 * tick_rate) |_| w.step();
    // Shot down on the way.
    try testing.expectEqual(@as(usize, 0), w.special_shots.items.len);
    try testing.expect(!w.get(b).?.disabled(.weapons));
}

test "tech assimilation: the target's special becomes the ship's" {
    const borg_sp = [_]types.Special{.{ .odf = "assim", .kind = .effect, .range = 800, .need_target = true, .fx = .{ .effect = .tech_assim } }};
    const fed_sp = [_]types.Special{.{ .odf = "regen", .kind = .regeneration, .value = 30 }};
    const borg: ObjectType = .{ .odf = "borg", .kind = .ship, .max_health = 100, .specials = &borg_sp, .movement = .{ .max_speed = 100, .accel = 5, .turn_rate = 3 } };
    const fed: ObjectType = .{ .odf = "fed", .kind = .ship, .max_health = 100, .specials = &fed_sp, .movement = .{ .max_speed = 100, .accel = 5, .turn_rate = 3 } };
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    try table.map.put(table.arena.allocator(), "fed", @constCast(&fed));
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.table = &table;
    const a = try w.spawn(makeEntity(&borg, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&fed, 2, .{ 300, 0, 0 }, 0, "b"));
    try w.useSpecial(a, 0, b);
    var buf: [max_specials]types.Special = undefined;
    const list = w.specialsOf(w.get(a).?, &buf);
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqual(types.SpecialKind.regeneration, list[1].kind);
    w.get(a).?.health = 50;
    try w.useSpecial(a, 1, null);
    try testing.expectEqual(@as(f32, 80), w.get(a).?.health);
}

test "cloak enhancer: a cloaked ally may fire while the aura is on" {
    const specials = [_]types.Special{.{ .odf = "enh", .kind = .effect, .cost = 1, .range = 600, .fx = .{ .effect = .toggle, .toggle = .cloak_enhance, .period = 0.4, .radius = 600 } }};
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .max_special_energy = 1000, .specials = &specials, .movement = .{ .max_speed = 100, .accel = 5, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const c = try w.spawn(makeEntity(&ship, 1, .{ 200, 0, 0 }, 0, "c"));
    w.get(a).?.special_energy = 1000;
    w.get(c).?.cloaked = true;
    try testing.expect(!w.get(c).?.canFire());
    try w.useSpecial(a, 0, null);
    w.step();
    try testing.expect(w.get(c).?.canFire());
    try w.useSpecial(a, 0, null);
    for (0..tick_rate) |_| w.step();
    try testing.expect(!w.get(c).?.canFire());
}

test "a special ordered out of range: the ship closes in and fires it" {
    const specials = [_]types.Special{
        .{ .odf = "tractor", .kind = .hold, .cost = 0, .range = 100, .need_target = true, .duration = 5 },
    };
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .radius = 10, .specials = &specials, .movement = .{ .max_speed = 100, .accel = 5, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 2, .{ 800, 0, 0 }, 0, "b"));
    try w.commandSpecial(a, 0, b, null);
    try testing.expectEqual(Duty.special, w.get(a).?.duty);
    var fired = false;
    for (0..20 * tick_rate) |_| {
        w.step();
        if (w.get(b).?.held > 0) {
            fired = true;
            break;
        }
    }
    try testing.expect(fired);
    try testing.expectEqual(Duty.none, w.get(a).?.duty);
    try testing.expect(World.distance(w.get(a).?.position, w.get(b).?.position) <= 100 + 20 + 5);
}

test "special weapons: energy, cooldown, hold, regeneration, self destruct" {
    const specials = [_]types.Special{
        .{ .odf = "tractor", .kind = .hold, .cost = 0, .range = 200, .need_target = true, .duration = 5 },
        .{ .odf = "regen", .kind = .regeneration, .cost = 80, .value = 30 },
        .{ .odf = "boom", .kind = .self_destruct, .value = 300, .duration = 2 },
    };
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .max_special_energy = 100, .special_energy_rate = 10, .specials = &specials, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 2, .{ 150, 0, 0 }, 0, "b"));
    const far = try w.spawn(makeEntity(&ship, 2, .{ 1000, 0, 0 }, 0, "far"));

    try testing.expectError(error.NeedsTarget, w.useSpecial(a, 0, null));
    try testing.expectError(error.OutOfRange, w.useSpecial(a, 0, far));
    try w.useSpecial(a, 0, b);
    try testing.expect(!w.get(b).?.canMove());
    w.order(b, .{ 150, 0, 1000 });
    for (0..20) |_| w.step();
    try testing.expectEqual(@as(f32, 0), w.get(b).?.position[2]);
    for (0..40) |_| w.step();
    try testing.expect(w.get(b).?.canMove());

    w.get(a).?.health = 50;
    try w.useSpecial(a, 1, null);
    try testing.expectEqual(@as(f32, 80), w.get(a).?.health);
    try testing.expectError(error.NotReady, w.useSpecial(a, 1, null));
    for (0..10) |_| w.step(); // cooldown over; 20 + 10 energy < 80
    try testing.expectError(error.NoEnergy, w.useSpecial(a, 1, null));

    // Bring b back next to a, then blow it up.
    w.get(b).?.position = .{ 150, 0, 0 };
    w.order(b, .{ 150, 0, 0 });
    // Using it again stops the countdown; a third use starts it anew.
    try w.useSpecial(b, 2, null);
    w.step();
    try w.useSpecial(b, 2, null);
    try testing.expectEqual(@as(f32, 0), w.get(b).?.destruct_timer);
    try testing.expectEqual(Topic.SelfDestructCancel, w.announcements.items[w.announcements.items.len - 1].topic);
    for (0..25) |_| w.step();
    try testing.expect(w.get(b).?.alive);
    try w.useSpecial(b, 2, null);
    for (0..25) |_| w.step();
    try testing.expect(!w.get(b).?.alive);
    try testing.expect(w.get(a).?.health < 80 or w.get(a).?.shields < 100);
}

test "cloaking: not targeted, cannot fire, revealed by detection" {
    const gun: types.Weapon = .{ .odf = "gun", .range = 500, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 10, .speed = 1e6 } };
    const weapons = [_]types.Weapon{gun};
    const sp = [_]types.Special{.{ .odf = "cloak", .kind = .cloak, .cost = 50 }};
    const detect = [_]types.Special{.{ .odf = "detect", .kind = .detect_cloak, .cost = 0, .duration = 10 }};
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .max_special_energy = 100, .weapons = &weapons, .specials = &sp };
    const scout: ObjectType = .{ .odf = "scout", .kind = .ship, .max_health = 100, .max_special_energy = 100, .range_scan = 600, .specials = &detect };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 2, .{ 300, 0, 0 }, 0, "b"));
    try w.useSpecial(a, 0, null);
    for (0..30) |_| w.step();
    try testing.expectEqual(@as(f32, 100), w.get(a).?.shields); // not shot at
    try testing.expect(w.get(b).?.shields == 100); // a cannot fire
    // Detection is always on: it cannot be fired, and a detector
    // nearby reveals a.
    const c = try w.spawn(makeEntity(&scout, 2, .{ 2000, 0, 0 }, 0, "c"));
    try testing.expectError(error.Unsupported, w.useSpecial(c, 0, null));
    for (0..10) |_| w.step();
    try testing.expectEqual(@as(f32, 100), w.get(a).?.shields); // out of its scan range
    w.get(c).?.position = .{ 650, 0, 0 }; // a 650 away: still out of it
    for (0..10) |_| w.step();
    try testing.expectEqual(@as(f32, 100), w.get(a).?.shields);
    w.get(c).?.position = .{ 550, 0, 0 }; // within its 600
    for (0..10) |_| w.step();
    try testing.expect(w.get(a).?.shields < 100);
}

test "cloaking: an attack order decloaks in weapon range; idle only when hit" {
    const gun: types.Weapon = .{ .odf = "gun", .range = 500, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 10, .speed = 1e6 } };
    const weapons = [_]types.Weapon{gun};
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 1000, .range_scan = 3000, .weapons = &weapons, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    const hulk: ObjectType = .{ .odf = "h", .kind = .ship, .max_health = 1000, .range_scan = 3000 };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&hulk, 2, .{ 300, 0, 0 }, 0, "b"));
    w.get(a).?.cloaked = true;
    for (0..30) |_| w.step();
    // An enemy next to it does not draw it out.
    try testing.expect(w.get(a).?.cloaked);
    try testing.expect(w.get(a).?.attack == null);
    // Out of range it closes in cloaked, then decloaks and fires.
    w.get(b).?.position = .{ 1500, 0, 0 };
    w.orderAttack(a, b);
    for (0..20) |_| w.step();
    try testing.expect(w.get(a).?.cloaked);
    for (0..300) |_| w.step();
    try testing.expect(!w.get(a).?.cloaked);
    const hurt = w.get(b).?.shields < 1000 or w.get(b).?.health < 1000;
    try testing.expect(hurt);
    // Idle and cloaked again: a hit brings it out.
    w.get(a).?.attack = null;
    w.get(a).?.attack_ordered = false;
    w.get(a).?.goal = null;
    w.get(a).?.post = w.get(a).?.position;
    w.get(a).?.cloaked = true;
    w.step();
    try testing.expect(w.get(a).?.cloaked);
    w.get(a).?.last_hit_tick = w.tick;
    w.step();
    try testing.expect(!w.get(a).?.cloaked);
}

test "scan area: whole cells of the map's 128-cell grid, as in fed04" {
    // a2_fed04: 19600 x 12800, cells of 153.125; a neutral zone array
    // (range 2000) covers 14 cells.
    const bounds: [2][3]f32 = .{ .{ 0, 0, 0 }, .{ 19600, 0, 12800 } };
    const a = World.ScanArea.init(bounds, .{ 13437, 0, 11974 }, 2000);
    const half = [_]i32{ 14, 14, 14, 14, 13, 13, 13, 12, 11, 11, 10, 9, 7, 6, 3 };
    try testing.expectEqual(@as(i32, 14), a.radius);
    try testing.expectEqualSlices(i32, &half, a.half[0..15]);
    try testing.expect(a.covers(.{ 15564, 0, 12013 })); // 2127 away
    try testing.expect(!a.covers(.{ 15651, 0, 12100 })); // 2218 away, the next cell
    try testing.expect(!World.ScanArea.init(null, .{ 13437, 0, 11974 }, 2000).covers(.{ 15564, 0, 12013 }));
    // Off the map nothing is covered.
    try testing.expect(!World.ScanArea.init(bounds, .{ 100, 0, 100 }, 2000).covers(.{ -400, 0, 100 }));
}

test "cloak detection is each team's own, shared with its allies" {
    const detect = [_]types.Special{.{ .odf = "detect", .kind = .detect_cloak, .cost = 0, .duration = 10 }};
    const plain: ObjectType = .{ .odf = "p", .kind = .ship, .max_health = 100, .range_scan = 1000 };
    const sensor: ObjectType = .{ .odf = "d", .kind = .sensor, .max_health = 100, .range_scan = 500, .specials = &detect };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const c = try w.spawn(makeEntity(&plain, 1, .{ 0, 0, 0 }, 0, "c"));
    w.get(c).?.cloaked = true;
    _ = try w.spawn(makeEntity(&plain, 2, .{ 300, 0, 0 }, 0, "near"));
    const d = try w.spawn(makeEntity(&sensor, 3, .{ -300, 0, 0 }, 0, "detector"));
    for ([_]bool{ true, false }) |fog| {
        w.fog = fog;
        w.setAlliances(&.{ 0, 1, 2, 3 });
        w.updateVisibility();
        try testing.expect(w.get(c).?.seenBy(1));
        // Team 3's detector says nothing to team 2, however near it is.
        try testing.expect(!w.get(c).?.seenBy(2) and !w.get(c).?.visibleTo(2));
        try testing.expect(w.get(c).?.seenBy(3) and w.get(c).?.visibleTo(3));
        w.setAlliances(&.{ 0, 1, 2, 2 });
        w.updateVisibility();
        try testing.expect(w.get(c).?.seenBy(2) and w.get(c).?.visibleTo(2));
    }
    // Out of the detector's reach it is gone at once.
    w.get(d).?.position = .{ -600, 0, 0 };
    w.updateVisibility();
    try testing.expect(!w.get(c).?.seenBy(3) and !w.get(c).?.visibleTo(3));
}

test "overlapping ships separate" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .radius = 25, .movement = .{ .max_speed = 100 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 1, .{ 5, 0, 0 }, 0, "b"));
    for (0..30) |_| w.step();
    try testing.expect(World.distance(w.get(a).?.position, w.get(b).?.position) >= 39);
}

test {
    _ = types;
    _ = formation;
    _ = economy;
    _ = skirmish;
    _ = debrief;
    _ = techtext;
    _ = nav;
    _ = placement;
    _ = fmath;
    _ = ai;
    _ = strategic;
    _ = aigoals;
}

test "visibility: sensor range, allies share, cloak hides" {
    const scanner: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 10, .range_scan = 800 };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const a = try w.spawn(.{ .id = 0, .odf = "s", .label = "a", .team = 1, .position = .{ 0, 0, 0 }, .heading = 0, .movement = .{}, .object_type = &scanner, .health = 10 });
    const near = try w.spawn(.{ .id = 0, .odf = "s", .label = "n", .team = 2, .position = .{ 700, 0, 0 }, .heading = 0, .movement = .{}, .object_type = &scanner, .health = 10 });
    const far = try w.spawn(.{ .id = 0, .odf = "s", .label = "f", .team = 2, .position = .{ 2000, 0, 0 }, .heading = 0, .movement = .{}, .object_type = &scanner, .health = 10 });
    const ally = try w.spawn(.{ .id = 0, .odf = "s", .label = "x", .team = 3, .position = .{ 2600, 0, 0 }, .heading = 0, .movement = .{}, .object_type = &scanner, .health = 10 });
    w.updateVisibility();
    try testing.expect(w.get(near).?.seenBy(1));
    try testing.expect(!w.get(far).?.seenBy(1));
    try testing.expect(w.get(a).?.seenBy(2)); // near sees a too
    try testing.expect(w.get(far).?.seenBy(3));
    w.setAlliances(&.{ 0, 1, 2, 1 });
    w.updateVisibility();
    try testing.expect(w.get(far).?.seenBy(1)); // through ally 3
    try testing.expect(w.get(ally).?.seenBy(1));
    w.get(near).?.cloaked = true;
    w.updateVisibility();
    try testing.expect(!w.get(near).?.seenBy(1));
    try testing.expect(w.get(near).?.seenBy(2));
}

test "alert and movement autonomy decide who fires and who gives chase" {
    const gun: types.Weapon = .{ .odf = "gun", .range = 500, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 10, .speed = 1e6 } };
    const weapons = [_]types.Weapon{gun};
    const armed: ObjectType = .{ .odf = "armed", .kind = .ship, .max_health = 100, .weapons = &weapons, .range_scan = 1200, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const hull: ObjectType = .{ .odf = "hull", .kind = .ship, .max_health = 100 };
    const Case = struct { alert: Alert, autonomy: Autonomy, distance: f32, hit: bool };
    const cases = [_]Case{
        .{ .alert = .green, .autonomy = .high, .distance = 300, .hit = false },
        .{ .alert = .yellow, .autonomy = .high, .distance = 300, .hit = false },
        .{ .alert = .red, .autonomy = .low, .distance = 300, .hit = true },
        .{ .alert = .yellow, .autonomy = .high, .distance = 700, .hit = false },
        .{ .alert = .red, .autonomy = .low, .distance = 700, .hit = false },
        .{ .alert = .red, .autonomy = .medium, .distance = 700, .hit = true },
        .{ .alert = .red, .autonomy = .medium, .distance = 1100, .hit = false },
        .{ .alert = .red, .autonomy = .high, .distance = 1100, .hit = true },
    };
    for (cases) |c| {
        var w = World.init(testing.allocator, 3);
        defer w.deinit();
        const a = try w.spawn(makeEntity(&armed, 1, .{ 0, 0, 0 }, 0, "a"));
        const b = try w.spawn(makeEntity(&hull, 2, .{ 0, 0, c.distance }, 0, "b"));
        w.setAlert(a, c.alert);
        w.setMoveAutonomy(a, c.autonomy);
        for (0..200) |_| w.step();
        const hit = w.get(b).?.health < 100 or w.get(b).?.shields < 100;
        try testing.expectEqual(c.hit, hit);
    }
}

test "target priority: attack power over shields, not distance" {
    const gun: types.Weapon = .{ .odf = "gun", .range = 500, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 0.001, .speed = 1e6 } };
    const weapons = [_]types.Weapon{gun};
    const turret: ObjectType = .{ .odf = "turret", .kind = .starbase, .max_health = 100, .weapons = &weapons, .range_scan = 1200 };
    const armed: ObjectType = .{ .odf = "armed", .kind = .ship, .max_health = 100, .weapons = &weapons, .range_scan = 1200, .movement = .{ .max_speed = 1, .accel = 1, .turn_rate = 3 } };
    const freighter: ObjectType = .{ .odf = "freighter", .kind = .ship, .max_health = 1000 };
    const scout: ObjectType = .{ .odf = "scout", .kind = .ship, .max_health = 1000, .attack_power = 0.1 };
    const battleship: ObjectType = .{ .odf = "battleship", .kind = .ship, .max_health = 1000, .attack_power = 1 };
    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&armed, 1, .{ 0, 0, 0 }, 0, "a"));
    const fixed = try w.spawn(makeEntity(&turret, 1, .{ 0, 0, 0 }, 0, "t"));
    _ = try w.spawn(makeEntity(&freighter, 2, .{ 0, 0, 100 }, 0, "f"));
    const weak = try w.spawn(makeEntity(&scout, 2, .{ 0, 0, 200 }, 0, "s"));
    const big = try w.spawn(makeEntity(&battleship, 2, .{ 0, 0, 400 }, 0, "b"));
    w.get(weak).?.shields = 0;
    for (0..2) |_| {
        w.get(big).?.shields = 500;
        w.step();
    }
    // 0.1 / 1 beats 1 / 500, and both the nearer freighter.
    try testing.expectEqual(@as(?u32, weak), w.get(a).?.attack);
    // Once its shields fail, a ship on red alert turns to the battleship;
    // a station keeps the target it has.
    for (0..3 * tick_rate) |_| {
        w.get(big).?.shields = 0;
        w.step();
    }
    try testing.expectEqual(@as(?u32, big), w.get(a).?.attack);
    try testing.expectEqual(@as(?u32, weak), w.get(fixed).?.attack);
}

test "yellow alert: fires back only; idle ships go after who hits a friend" {
    const gun: types.Weapon = .{ .odf = "gun", .range = 300, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 1, .speed = 1e6 } };
    const weapons = [_]types.Weapon{gun};
    const armed: ObjectType = .{ .odf = "armed", .kind = .ship, .max_health = 1000, .weapons = &weapons, .range_scan = 1200, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const hull: ObjectType = .{ .odf = "hull", .kind = .ship, .max_health = 1000 };
    for ([_]Alert{ .green, .yellow }) |alert| {
        var w = World.init(testing.allocator, 3);
        defer w.deinit();
        const a = try w.spawn(makeEntity(&armed, 1, .{ 0, 0, 0 }, 0, "a"));
        const foe = try w.spawn(makeEntity(&hull, 2, .{ 0, 0, 200 }, 0, "b"));
        const friend = try w.spawn(makeEntity(&hull, 1, .{ 600, 0, 0 }, 0, "c"));
        const raider = try w.spawn(makeEntity(&hull, 2, .{ 900, 0, 0 }, 0, "d"));
        w.setAlert(a, alert);
        for (0..5 * tick_rate) |_| w.step();
        try testing.expectEqual(@as(f32, 1000), w.get(foe).?.health);
        // Hit itself, it fires at what is in range.
        w.get(a).?.last_hit_tick = w.tick;
        w.get(a).?.last_attacker = foe;
        for (0..3 * tick_rate) |_| w.step();
        try testing.expectEqual(alert == .yellow, w.get(foe).?.health < 1000);
        // A friend hit: after the raider, out of weapon range.
        w.destroy(w.get(foe).?);
        for (0..tick_rate) |_| w.step();
        w.get(friend).?.last_hit_tick = w.tick;
        w.get(friend).?.last_attacker = raider;
        for (0..15 * tick_rate) |_| w.step();
        try testing.expectEqual(alert == .yellow, w.get(raider).?.health < 1000);
    }
}

test "guard stays with its charge, patrol goes back and forth" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    const guard = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "g"));
    const charge = try w.spawn(makeEntity(&ship, 1, .{ 1500, 0, 0 }, 0, "c"));
    const walker = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 3000 }, 0, "p"));
    w.orderGuard(guard, charge);
    w.orderPatrol(walker, .{ 800, 0, 3000 });
    var reached_far = false;
    var back_home = false;
    for (0..1500) |_| {
        w.step();
        const p = w.get(walker).?.position;
        if (p[0] > 770) reached_far = true;
        if (reached_far and p[0] < 30) back_home = true;
    }
    try testing.expect(World.distance(w.get(guard).?.position, w.get(charge).?.position) < guard_distance + 50);
    try testing.expectEqual(Duty.guard, w.get(guard).?.duty);
    try testing.expect(reached_far and back_home);
    try testing.expectEqual(Duty.patrol, w.get(walker).?.duty);
}

test "decommission: recycled at a shipyard for a refund, without an explosion" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .build_time = 20, .costs = .{ .dilithium = 100, .metal = 200, .crew = 40 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const yard: ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 1000, .decommission_facility = true };
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    _ = try w.spawn(makeEntity(&yard, 1, .{ 0, 0, 2000 }, 0, "y"));
    const s = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "s"));
    w.orderDecommission(s);
    var ticks: usize = 0;
    while (w.get(s).?.alive and ticks < 2000) : (ticks += 1) w.step();
    const e = w.get(s).?;
    try testing.expect(!e.alive and e.recycled);
    try testing.expect(World.distance(e.position, .{ 0, 0, 2000 }) <= recycle_reach + 10);
    try testing.expectEqual(@as(f32, 50), w.teams[1].dilithium);
    try testing.expectEqual(@as(f32, 100), w.teams[1].metal);
    try testing.expectEqual(@as(f32, 40), w.teams[1].crew);
    try testing.expectEqual(@as(usize, 0), w.destroyed.items.len);
}

test "transport reinforces friends and captures an enemy with its shields down; recrew" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .race = "federation", .max_health = 100, .max_crew = 100, .costs = .{ .crew = 100 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const station: ObjectType = .{ .odf = "base", .kind = .station, .max_health = 1000, .costs = .{ .crew = 300 } };
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const friend = try w.spawn(makeEntity(&ship, 1, .{ 300, 0, 0 }, 0, "f"));
    const foe = try w.spawn(makeEntity(&ship, 2, .{ 0, 0, 900 }, 0, "e"));
    w.get(friend).?.crew = 50;
    // Friends: 5 crew a second, arriving at once, until the friend is full.
    w.orderTransport(a, friend);
    w.step();
    // While a party goes the sender marks its target (the sparkle on
    // both ends, Craft::StartTransport).
    try testing.expectEqual(friend, w.get(a).?.transporting);
    try testing.expectEqual(@as(u32, 0), w.get(friend).?.transporting);
    // Each party sent is recorded for its sound (transprt.wav at both ends).
    var heard = false;
    for (0..2 * tick_rate) |_| {
        for (w.parties.items) |p| if (p.from == a and p.to == friend) {
            heard = true;
        };
        if (heard) break;
        w.step();
    }
    try testing.expect(heard);
    for (0..20 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(f32, 100), w.get(friend).?.crew);
    try testing.expectEqual(@as(f32, 50), w.get(a).?.crew);
    // The friend is full: the transport is over, and so is the sparkle.
    try testing.expectEqual(@as(u32, 0), w.get(a).?.transporting);
    // Shields up: no boarding.
    w.get(foe).?.crew = 5;
    w.setAlert(a, .green);
    w.setAlert(foe, .green);
    w.orderTransport(a, foe);
    for (0..10 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(i32, 2), w.get(foe).?.team);
    try testing.expectEqual(@as(f32, 50), w.get(a).?.crew);
    // Shields down: each party of 5 counts as 5 x 1 / (1 x 1.5) = 3.33
    // defenders; the second takes the ship, which takes the captors' race.
    w.get(foe).?.shields = 0;
    w.get(foe).?.race_override = "borg";
    for (0..4 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(i32, 1), w.get(foe).?.team);
    try testing.expectEqualStrings("federation", w.get(foe).?.race());
    try testing.expect(w.get(foe).?.crew >= 2.4);
    try testing.expect(w.get(a).?.crew < 50);
    // Recrew: a station takes 10 crew a second from the team until full.
    const base = try w.spawn(makeEntity(&station, 1, .{ 5000, 0, 0 }, 0, "b"));
    w.get(base).?.crew = 100;
    w.teams[1].crew = 150;
    w.recrew(base);
    for (0..5 * tick_rate) |_| w.step();
    try testing.expect(w.get(base).?.crew > 140 and w.get(base).?.crew < 160);
    for (0..15 * tick_rate) |_| w.step();
    try testing.expect(w.get(base).?.crew >= 249.9 and w.get(base).?.crew <= 250.1);
    try testing.expect(w.teams[1].crew < 0.1);
}

test "capture: approach, beam while the shields are down, end once taken; assault attacks capture by special weapon autonomy" {
    const assault: ObjectType = .{ .odf = "assault", .kind = .ship, .race = "federation", .max_health = 100, .max_crew = 100, .costs = .{ .crew = 100 }, .assault = true, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .race = "federation", .max_health = 100, .max_crew = 100, .costs = .{ .crew = 100 } };
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&assault, 1, .{ 0, 0, 0 }, 0, "a"));
    const foe = try w.spawn(makeEntity(&ship, 2, .{ 0, 0, 1500 }, 0, "e"));
    w.setAlert(foe, .green);
    w.get(foe).?.crew = 5;
    w.get(foe).?.shields = 0;
    w.orderCapture(a, foe);
    try testing.expect(w.get(a).?.capture);
    // Out of transporter range: it closes in, then beams.
    var taken_at: ?usize = null;
    for (0..30 * tick_rate) |i| {
        w.step();
        if (taken_at == null and w.get(foe).?.team == 1) taken_at = i;
    }
    try testing.expect(taken_at != null);
    try testing.expectEqual(@as(i32, 1), w.get(foe).?.team);
    try testing.expect(!w.get(a).?.capture);
    try testing.expect(w.get(a).?.attack == null);
    // The transporter beams on: the captured ship is crewed until the
    // sender would drop below its red crew level.
    try testing.expect(w.get(foe).?.crew > 30);
    try testing.expectEqual(Duty.none, w.get(a).?.duty);
    // An assault ship's attack order is a capture with special weapon
    // autonomy (or for a computer player), whatever the alert.
    const foe2 = try w.spawn(makeEntity(&ship, 2, .{ 0, 0, -800 }, 0, "e2"));
    const gun: ObjectType = .{ .odf = "gun", .kind = .ship, .max_health = 100, .max_crew = 100, .assault = true, .weapons = &.{.{ .odf = "w", .range = 400 }} };
    const b = try w.spawn(makeEntity(&gun, 1, .{ 500, 0, 0 }, 0, "b"));
    w.orderAttack(b, foe2);
    try testing.expect(!w.get(b).?.capture);
    w.setAlert(b, .green);
    w.setSpecialAutonomy(b, .medium);
    w.orderAttack(b, foe2);
    try testing.expect(w.get(b).?.capture);
}

test "assault ships board on their own only with special weapon autonomy" {
    const gun = [_]types.Weapon{.{ .odf = "w", .range = 400, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 0.001, .speed = 1e6 } }};
    const assault: ObjectType = .{ .odf = "assault", .kind = .ship, .race = "federation", .max_health = 100, .max_crew = 100, .costs = .{ .crew = 100 }, .assault = true, .weapons = &gun, .range_scan = 900, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .race = "federation", .max_health = 100, .max_crew = 100, .costs = .{ .crew = 100 } };
    const Case = struct { sw: SpecialAutonomy = .none, crew: f32 = 100, alert: Alert = .red, computer: bool = false, taken: bool };
    for ([_]Case{
        .{ .taken = false },
        .{ .sw = .medium, .taken = true },
        .{ .sw = .medium, .crew = 45, .taken = false },
        .{ .sw = .high, .crew = 45, .taken = true },
        .{ .sw = .high, .alert = .yellow, .taken = false },
        .{ .computer = true, .taken = true },
    }) |c| {
        var w = World.init(testing.allocator, 5);
        defer w.deinit();
        w.ai_paused = true;
        if (c.computer) w.setComputer(1, .{});
        const a = try w.spawn(makeEntity(&assault, 1, .{ 0, 0, 0 }, 0, "a"));
        const foe = try w.spawn(makeEntity(&ship, 2, .{ 0, 0, 600 }, 0, "e"));
        try testing.expectEqual(if (c.computer) SpecialAutonomy.high else .none, w.get(a).?.special_autonomy);
        if (!c.computer) w.setSpecialAutonomy(a, c.sw);
        w.setAlert(a, c.alert);
        w.get(a).?.crew = c.crew;
        w.get(foe).?.crew = 5;
        w.get(foe).?.shields = 0;
        for (0..30 * tick_rate) |_| w.step();
        try testing.expectEqual(@as(i32, if (c.taken) 1 else 2), w.get(foe).?.team);
        // Taken, it is no target any more, and gets a crew.
        if (c.taken) {
            try testing.expect(w.get(a).?.attack == null);
            if (c.crew == 100) try testing.expect(w.get(foe).?.crew > 20);
        }
    }
}

test "a team's ships hold their fire on a ship it is boarding" {
    const gun = [_]types.Weapon{.{ .odf = "w", .range = 400, .shot_delay = 0.5, .hit_chance = 1, .ordnance = .{ .damage = 0.01, .speed = 1e6 } }};
    const assault: ObjectType = .{ .odf = "assault", .kind = .ship, .race = "federation", .max_health = 100, .max_crew = 1000, .costs = .{ .crew = 1000 }, .assault = true };
    const cruiser: ObjectType = .{ .odf = "cruiser", .kind = .ship, .race = "federation", .max_health = 100, .weapons = &gun, .range_scan = 900 };
    const prey: ObjectType = .{ .odf = "prey", .kind = .ship, .race = "federation", .max_health = 100, .max_crew = 5000, .costs = .{ .crew = 5000 }, .attack_power = 1 };
    const Case = struct { boarding: bool = true, team: i32 = 1, ordered: bool = false, other: bool = false, hits: bool, hits_other: bool = false };
    for ([_]Case{
        .{ .boarding = false, .hits = true },
        // Whoever picks its own target holds its fire, or takes another.
        .{ .hits = false },
        .{ .other = true, .hits = false, .hits_other = true },
        // Ordered, it holds its fire all the same.
        .{ .ordered = true, .hits = false },
        .{ .ordered = true, .other = true, .hits = false },
        // Allies are not held back.
        .{ .team = 3, .hits = true },
    }) |c| {
        var w = World.init(testing.allocator, 5);
        defer w.deinit();
        w.allied[1][3] = true;
        w.allied[3][1] = true;
        const a = try w.spawn(makeEntity(&assault, 1, .{ 0, 0, 0 }, 0, "a"));
        const foe = try w.spawn(makeEntity(&prey, 2, .{ 0, 0, 200 }, 0, "e"));
        w.get(foe).?.shields = 0;
        w.get(foe).?.shield_wait = 1000;
        const other = if (c.other) try w.spawn(makeEntity(&prey, 2, .{ 200, 0, 200 }, 0, "o")) else 0;
        if (c.boarding) w.orderCapture(a, foe);
        w.step();
        w.step();
        try testing.expectEqual(c.boarding, w.get(foe).?.boarded_by == 1 << 1);
        const g = try w.spawn(makeEntity(&cruiser, c.team, .{ 100, 0, 0 }, 0, "g"));
        if (c.ordered) w.orderAttack(g, foe);
        for (0..5 * tick_rate) |_| w.step();
        try testing.expectEqual(c.hits, w.get(foe).?.health < 100);
        if (c.other) try testing.expectEqual(c.hits_other, w.get(other).?.shields < 100 or w.get(other).?.health < 100);
        if (c.ordered) {
            // Kept, and fired at again once the boarding is over.
            try testing.expectEqual(foe, w.get(g).?.attack.?);
            w.stop(a);
            for (0..5 * tick_rate) |_| w.step();
            try testing.expect(w.get(foe).?.health < 100);
        }
    }
}

test "new ships take over their yard's alert and autonomies" {
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .build_time = 1, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const yard: ObjectType = .{ .odf = "y", .kind = .shipyard, .max_health = 100 };
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    const y = try w.spawn(makeEntity(&yard, 1, .{ 0, 0, 0 }, 0, "y"));
    w.setAlert(y, .yellow);
    w.setMoveAutonomy(y, .low);
    w.setSpecialAutonomy(y, .high);
    w.get(y).?.queue[0] = &ship;
    w.get(y).?.build_paid = true;
    for (0..5 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(usize, 2), w.entities.items.len);
    const n = w.entities.items[1];
    try testing.expectEqual(Alert.yellow, n.alert);
    try testing.expectEqual(Autonomy.low, n.move_autonomy);
    try testing.expectEqual(SpecialAutonomy.high, n.special_autonomy);
}

test "transporters: races that cannot be commandeered or commandeer" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .max_crew = 100, .costs = .{ .crew = 100 } };
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const own = try w.spawn(makeEntity(&ship, 1, .{ 200, 0, 0 }, 0, "o"));
    const foe = try w.spawn(makeEntity(&ship, 2, .{ 0, 0, 200 }, 0, "f"));
    w.get(own).?.crew = 50;
    w.race_crew[2].can_be_commandeered = false;
    w.orderTransport(a, foe);
    try testing.expectEqual(Duty.none, w.get(a).?.duty);
    w.race_crew[2].can_be_commandeered = true;
    w.race_crew[1].can_commandeer = false;
    w.orderTransport(a, foe);
    try testing.expectEqual(Duty.none, w.get(a).?.duty);
    // Its own team's ships it may still reinforce.
    w.orderTransport(a, own);
    try testing.expectEqual(Duty.transport, w.get(a).?.duty);
}

test "announcements: ship construction begins and completes, cancelling" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .build_time = 1, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    try table.map.put(table.arena.allocator(), "ship", @constCast(&ship));
    const items = [_][]const u8{"ship"};
    const yard: ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 1000, .build_items = &items };
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    const y = try w.spawn(makeEntity(&yard, 1, .{ 0, 0, 0 }, 0, "y"));
    try w.queueBuild(&table, y, "ship");
    var heard: [2]usize = .{ 0, 0 };
    for (0..3 * tick_rate) |_| {
        w.step();
        for (w.announcements.items) |an| switch (an.topic) {
            .ShipConstructionBegin => heard[0] += 1,
            .ShipConstructionComplete => heard[1] += 1,
            else => {},
        };
        w.announcements.clearRetainingCapacity();
    }
    try testing.expectEqual([2]usize{ 1, 1 }, heard);
    try w.queueBuild(&table, y, "ship");
    w.step();
    w.announcements.clearRetainingCapacity();
    w.cancelBuildAt(y, 0);
    try testing.expectEqual(Topic.ConstructionCancelled, w.announcements.items[0].topic);
}

test "boarding a colonised planet: it changes hands, ColonyLost and PlanetConquered" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .race = "federation", .max_health = 100, .max_crew = 100, .costs = .{ .crew = 100 } };
    const planet: ObjectType = .{ .odf = "p", .kind = .planet, .max_health = 1, .radius = 100, .colonizable = true };
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const p = try w.spawn(makeEntity(&planet, 0, .{ 0, 0, 300 }, 0, "p"));
    w.get(p).?.colonized_by = 2;
    w.get(p).?.crew = 4;
    w.orderTransport(a, p);
    try testing.expectEqual(Duty.transport, w.get(a).?.duty);
    var lost = false;
    var conquered = false;
    for (0..4 * tick_rate) |_| {
        w.step();
        for (w.announcements.items) |an| {
            if (an.topic == .ColonyLost and an.team == 2) lost = true;
            if (an.topic == .PlanetConquered and an.team == 1) conquered = true;
        }
        w.announcements.clearRetainingCapacity();
    }
    try testing.expectEqual(@as(i32, 1), w.get(p).?.colonized_by);
    try testing.expect(lost and conquered);
}

test "transport on red alert: the ship closes in past its weapon range and beams" {
    const gun: types.Weapon = .{ .odf = "gun", .range = 1200, .shot_delay = 5, .ordnance = .{ .damage = 1, .speed = 1e6 } };
    const guns = [_]types.Weapon{gun};
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .race = "federation", .max_health = 300, .max_crew = 100, .costs = .{ .crew = 100 }, .weapons = &guns, .movement = .{ .max_speed = 100, .accel = 5, .turn_rate = 3 } };
    const prey: ObjectType = .{ .odf = "prey", .kind = .ship, .max_health = 300, .max_crew = 40, .costs = .{ .crew = 40 } };
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&prey, 2, .{ 900, 0, 0 }, 0, "b"));
    w.setAlert(a, .red);
    w.get(b).?.crew = 0;
    w.get(b).?.shields = 0;
    try testing.expect(w.canBeamTo(w.get(a).?, w.get(b).?));
    w.orderTransport(a, b);
    for (0..20 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(i32, 1), w.get(b).?.team);
}

test "crew status: fewer crew, slower repairs and weapons" {
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .max_crew = 100, .costs = .{ .crew = 100 } };
    const id = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "s"));
    const e = w.get(id).?;
    try testing.expectEqual(CrewStatus.green, w.crewStatus(e));
    e.crew = 30;
    try testing.expectEqual(CrewStatus.yellow, w.crewStatus(e));
    try testing.expectEqual(@as(f32, 1.5), w.crewMultiplier(e, .repair));
    e.crew = 10;
    try testing.expectEqual(CrewStatus.red, w.crewStatus(e));
    try testing.expectEqual(@as(f32, 2), w.crewMultiplier(e, .weapon));
}

test "formation move: form up, travel at the slowest pace, end in the slots" {
    const fast: ObjectType = .{ .odf = "fast", .kind = .ship, .max_health = 100, .movement = .{ .max_speed = 150, .accel = 2, .turn_rate = 3 } };
    const slow: ObjectType = .{ .odf = "slow", .kind = .ship, .max_health = 100, .movement = .{ .max_speed = 80, .accel = 2, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 9);
    defer w.deinit();
    const lead = try w.spawn(makeEntity(&fast, 1, .{ 0, 0, 0 }, 0, "l"));
    const a = try w.spawn(makeEntity(&slow, 1, .{ 300, 0, -200 }, 0, "a"));
    const b = try w.spawn(makeEntity(&fast, 1, .{ -250, 0, 100 }, 0, "b"));
    const offsets = [_][3]f32{ .{ 0, 0, 0 }, .{ 100, 0, -100 }, .{ -100, 0, -100 } };
    // Target straight ahead (+z): right is +x.
    w.orderFormation(&.{ lead, a, b }, &offsets, .{ 0, 0, 4000 }, false);
    try testing.expect(w.get(lead).?.group != 0);
    var travelled = false;
    var max_lead_speed: f32 = 0;
    var ticks: usize = 0;
    while (w.get(lead).?.group != 0 and ticks < 4000) : (ticks += 1) {
        w.step();
        const gi = w.get(lead).?.group;
        if (gi == 0) break;
        const g = w.groups.items[gi - 1];
        if (g.phase == .travel) {
            travelled = true;
            max_lead_speed = @max(max_lead_speed, w.get(lead).?.speed);
        }
    }
    try testing.expect(travelled);
    try testing.expect(max_lead_speed <= 80.5);
    for (0..600) |_| w.step();
    try testing.expect(World.distance(w.get(lead).?.position, .{ 0, 0, 4000 }) < 40);
    try testing.expect(World.distance(w.get(a).?.position, .{ 100, 0, 3900 }) < 60);
    try testing.expect(World.distance(w.get(b).?.position, .{ -100, 0, 3900 }) < 60);
    try testing.expectEqual(@as(u16, 0), w.get(b).?.group);
    try testing.expectEqual(@as(f32, 0), w.get(b).?.speed_cap);
}

test "attack patterns: circling keeps the target in range and goes round it" {
    const gun: types.Weapon = .{ .odf = "gun", .range = 500, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 1, .speed = 1e6 } };
    const weapons = [_]types.Weapon{gun};
    const armed: ObjectType = .{ .odf = "armed", .kind = .ship, .max_health = 100, .range_scan = 800, .weapons = &weapons, .movement = .{ .max_speed = 120, .accel = 2, .turn_rate = 3 } };
    const hull: ObjectType = .{ .odf = "hull", .kind = .ship, .max_health = 10000 };
    for ([_]AttackMode{ .circle, .cloverleaf, .flyby }) |mode| {
        var w = World.init(testing.allocator, 4);
        defer w.deinit();
        const a = try w.spawn(makeEntity(&armed, 1, .{ 0, 0, -300 }, 0, "a"));
        const t = try w.spawn(makeEntity(&hull, 2, .{ 0, 0, 0 }, 0, "t"));
        w.setAttackMode(a, mode);
        w.orderAttack(a, t);
        var min_angle: f32 = 10;
        var max_angle: f32 = -10;
        var far: f32 = 0;
        for (0..600) |_| {
            w.step();
            const p = w.get(a).?.position;
            const ang = fmath.atan2(p[0], p[2]);
            min_angle = @min(min_angle, ang);
            max_angle = @max(max_angle, ang);
            far = @max(far, World.distance(p, .{ 0, 0, 0 }));
        }
        // It moved around the target and kept firing.
        try testing.expect(max_angle - min_angle > std.math.pi / 2.0);
        try testing.expect(w.get(t).?.health + w.get(t).?.shields < 20000 - 20);
        try testing.expect(far < 500 * 1.1 + 150);
    }
}

test "transport: shields drop while a party is in transit; no party below red crew status" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .max_crew = 100, .costs = .{ .crew = 100 }, .shield_rate = 50 };
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const friend = try w.spawn(makeEntity(&ship, 1, .{ 300, 0, 0 }, 0, "f"));
    const foe = try w.spawn(makeEntity(&ship, 2, .{ 0, 0, 300 }, 0, "e"));
    // To a friend with room for all: parties stop at 20% (Federation-like
    // default red status): the last leaves at 25 crew.
    w.get(friend).?.crew = 0;
    w.orderTransport(a, friend);
    for (0..30 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(f32, 20), w.get(a).?.crew);
    try testing.expectEqual(Duty.none, w.get(a).?.duty);
    // To an enemy: the sender's shields are down while the party flies.
    w.get(a).?.crew = 100;
    w.setAlert(a, .green);
    w.setAlert(foe, .green);
    w.get(foe).?.shields = 0;
    w.get(foe).?.crew = 1000;
    w.orderTransport(a, foe);
    var saw_down = false;
    for (0..2 * tick_rate) |_| {
        w.step();
        if (w.boarding.items.len > 0 and w.get(a).?.shields == 0) saw_down = true;
    }
    try testing.expect(saw_down);
}

test "repair ships: from their beam's range, no crew, friends that need it only" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 500, .max_crew = 100, .costs = .{ .crew = 100 } };
    const mender: ObjectType = .{ .odf = "rep", .kind = .ship, .max_health = 100, .repair_rate = 0.5, .range_scan = 800, .mine_beam = .{ .range = 200 }, .movement = .{ .max_speed = 150, .accel = 2, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 6);
    defer w.deinit();
    w.teams[1].crew = 1000;
    const a = try w.spawn(makeEntity(&ship, 1, .{ 180, 0, 0 }, 0, "a"));
    const foe = try w.spawn(makeEntity(&ship, 2, .{ 0, 0, 900 }, 0, "foe"));
    const r = try w.spawn(makeEntity(&mender, 1, .{ 0, 0, 0 }, 0, "r"));
    try testing.expect(!w.canMend(w.get(r).?, w.get(a).?)); // whole
    w.get(a).?.health = 100;
    w.get(a).?.crew = 40;
    w.get(foe).?.health = 100;
    try testing.expect(w.canMend(w.get(r).?, w.get(a).?));
    try testing.expect(!w.canMend(w.get(r).?, w.get(r).?));
    try testing.expect(!w.canMend(w.get(r).?, w.get(foe).?));
    w.orderMend(r, a);
    w.step();
    // 180 away: the beam reaches it at once.
    try testing.expectEqual(@as(?u32, a), w.mending(w.get(r).?));
    try testing.expect(w.get(a).?.health > 100);
    for (0..12 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(f32, 500), w.get(a).?.health);
    try testing.expectEqual(@as(f32, 40), w.get(a).?.crew);
    try testing.expect(w.get(r).?.duty == .none);
    try testing.expectEqual(@as(?u32, null), w.mending(w.get(r).?));
}

test "repair: one ship at a time in the dock; repair ships mend allies on their own" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 500, .max_crew = 100, .costs = .{ .crew = 100 }, .movement = .{ .max_speed = 150, .accel = 2, .turn_rate = 3 } };
    const yard: ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 1000, .repair_facility = true };
    const mender: ObjectType = .{ .odf = "rep", .kind = .ship, .max_health = 100, .repair_rate = 0.5, .range_scan = 800, .movement = .{ .max_speed = 150, .accel = 2, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 6);
    defer w.deinit();
    const y = try w.spawn(makeEntity(&yard, 1, .{ 0, 0, 0 }, 0, "y"));
    const a = try w.spawn(makeEntity(&ship, 1, .{ 600, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 1, .{ -600, 0, 0 }, 0, "b"));
    w.get(a).?.health = 100;
    w.get(b).?.health = 100;
    w.teams[1].crew = 1000;
    w.orderRepair(a);
    w.orderRepair(b);
    var both_docked = false;
    var ticks: usize = 0;
    while ((w.get(a).?.duty != .none or w.get(b).?.duty != .none) and ticks < 60 * tick_rate) : (ticks += 1) {
        w.step();
        const dock = w.get(y).?.repair_dock;
        // Never both repairing at once: the one not in the dock is whole
        // or still waiting at its old health.
        if (dock == a and w.get(b).?.health > 100 and w.get(b).?.health < 500) both_docked = true;
        if (dock == b and w.get(a).?.health > 100 and w.get(a).?.health < 500) both_docked = true;
    }
    try testing.expect(!both_docked);
    try testing.expectEqual(@as(f32, 500), w.get(a).?.health);
    try testing.expectEqual(@as(f32, 500), w.get(b).?.health);
    // 400 hull at 100 a second each: about 8 s plus travel.
    try testing.expect(ticks < 20 * tick_rate);

    // A repair ship notices a damaged ally and mends it at half the rates.
    const m = try w.spawn(makeEntity(&mender, 1, .{ 3000, 0, 0 }, 0, "m"));
    const c = try w.spawn(makeEntity(&ship, 1, .{ 3500, 0, 0 }, 0, "c"));
    w.get(c).?.health = 300;
    for (0..15 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(f32, 500), w.get(c).?.health);
    try testing.expectEqual(Duty.none, w.get(m).?.duty);
}

test "repair queue: along a curve into line, repaired at its head, out ahead; the next waits" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 500, .radius = 20, .max_crew = 100, .costs = .{ .crew = 100 }, .movement = .{ .max_speed = 150, .accel = 2, .turn_rate = 3 } };
    const yard: ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 1000, .radius = 100, .repair_facility = true };
    var w = World.init(testing.allocator, 6);
    defer w.deinit();
    const y = try w.spawn(makeEntity(&yard, 1, .{ 0, 0, 0 }, 0, "y"));
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 600 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 1, .{ 300, 0, 600 }, 0, "b"));
    w.get(a).?.health = 300;
    w.get(b).?.health = 300;
    w.teams[1].crew = 1000;
    w.orderRepair(a);
    w.step();
    w.orderRepair(b);
    var docked_at_point = false;
    var b_waited_outside = true;
    var ticks: usize = 0;
    while (w.get(a).?.duty != .none and ticks < 40 * tick_rate) : (ticks += 1) {
        w.step();
        const ea = w.get(a).?;
        // No model: the dock point is 1.5 radii out in front (0, 150);
        // the head of the line goes on into it.
        if (ea.dock_stage == 2 and w.get(y).?.repair_dock == a and @abs(ea.position[2] - 150) < 1 and @abs(ea.position[0]) < 1) docked_at_point = true;
        if (w.get(y).?.repair_dock == a and World.distance(w.get(b).?.position, .{ 0, 0, 0 }) < 100) b_waited_outside = false;
    }
    try testing.expect(docked_at_point);
    try testing.expect(b_waited_outside);
    // Out the dock's way (+z) until 1.1 x (20 + 100) past the dock point.
    try testing.expect(w.get(a).?.exit_from == y);
    for (0..2 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(u32, 0), w.get(a).?.exit_from);
    try testing.expect(w.get(a).?.position[2] >= 282);
    _ = w.get(y).?;
}

test "priority repair: no other orders until the ship is whole" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 500, .max_crew = 100, .costs = .{ .crew = 100 }, .movement = .{ .max_speed = 150, .accel = 2, .turn_rate = 3 } };
    const yard: ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 1000, .repair_facility = true };
    var w = World.init(testing.allocator, 6);
    defer w.deinit();
    _ = try w.spawn(makeEntity(&yard, 1, .{ 0, 0, 0 }, 0, "y"));
    const a = try w.spawn(makeEntity(&ship, 1, .{ 600, 0, 0 }, 0, "a"));
    w.get(a).?.health = 100;
    w.teams[1].crew = 1000;
    w.orderPriorityRepair(a);
    try testing.expect(w.get(a).?.priority_repair);
    // Move and stop orders are refused on the way.
    for (0..tick_rate) |_| w.step();
    w.order(a, .{ 5000, 0, 0 });
    w.stop(a);
    try testing.expectEqual(Duty.repair, w.get(a).?.duty);
    for (0..20 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(f32, 500), w.get(a).?.health);
    try testing.expect(!w.get(a).?.priority_repair);
    // Whole again: orders work.
    w.order(a, .{ 5000, 0, 0 });
    try testing.expect(w.get(a).?.goal != null);
}

test "black hole: pulls along a ship's heading and destroys it at the event radius" {
    const hole: ObjectType = .{ .odf = "hole", .kind = .black_hole, .event_radius = 70, .gravity_radius = 450 };
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .movement = .{ .max_speed = 100, .accel = 2, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 2);
    defer w.deinit();
    _ = try w.spawn(makeEntity(&hole, 0, .{ 0, 0, 0 }, 0, "h"));
    // Pointing away from the hole, close in: the pull along its heading
    // (GravityForce 50 x (450 / 150)^2 = 450 a second squared) beats its
    // engines (accel 2 x 100), so it slides back in.
    const backing = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 150 }, 0, "b"));
    // Flying away at full speed from deep in: drawn in too.
    const fleeing = try w.spawn(makeEntity(&ship, 1, .{ -120, 0, 0 }, -std.math.pi / 2.0, "f"));
    w.get(fleeing).?.speed = 100;
    w.order(fleeing, .{ -3000, 0, 0 });
    // Side on to the hole, as close: no pull along its heading, so it
    // stays where it is.
    const broadside = try w.spawn(makeEntity(&ship, 1, .{ 200, 0, 0 }, 0, "s"));
    // Facing the hole further out, where the pull (50 x (450 / 350)^2 =
    // 83) is less than its engines: it holds its place.
    const parked = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, -350 }, 0, "p"));
    // Near the edge, flying out: it makes it.
    const edge = try w.spawn(makeEntity(&ship, 1, .{ 440, 0, 0 }, 0, "e"));
    w.order(edge, .{ 2000, 0, 0 });
    for (0..30 * tick_rate) |_| w.step();
    try testing.expect(!w.get(backing).?.alive);
    try testing.expect(!w.get(fleeing).?.alive);
    try testing.expect(w.get(broadside).?.alive);
    try testing.expect(World.distance(w.get(broadside).?.position, .{ 200, 0, 0 }) < 1);
    try testing.expect(w.get(parked).?.alive);
    try testing.expect(World.distance(w.get(parked).?.position, .{ 0, 0, -350 }) < 1);
    try testing.expect(w.get(edge).?.alive);
    try testing.expect(World.distance(w.get(edge).?.position, .{ 2000, 0, 0 }) < 5);
}

test "wormholes: stuffed ships come out of that mouth one at a time" {
    const hole: ObjectType = .{ .odf = "worm", .kind = .wormhole, .radius = 50, .wormhole_time = 1 };
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .radius = 10, .max_health = 100, .movement = .{ .max_speed = 100, .accel = 2, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const in = try w.spawn(makeEntity(&hole, 0, .{ 0, 0, 0 }, 0, "in"));
    const out = try w.spawn(makeEntity(&hole, 0, .{ 5000, 0, 5000 }, 0, "out"));
    w.linkWormholes(in, out);
    var ids: [2]u32 = undefined;
    for (&ids) |*id| {
        id.* = try w.spawn(makeEntity(&ship, 1, .{ -900, 0, 2000 }, 0, "s"));
        w.stuffIntoWormhole(id.*, in);
        // Inside at once and off the map; a move order waits.
        try testing.expect(w.get(id.*).?.position[0] < -9000);
        if (id == &ids[1]) w.orderMove(id.*, .{ 1000, 0, 0 });
        try testing.expectEqual(Duty.wormhole, w.get(id.*).?.duty);
    }
    var first_out: ?usize = null;
    var second_out: ?usize = null;
    for (0..400) |k| {
        w.step();
        const a = w.get(ids[0]).?;
        const b = w.get(ids[1]).?;
        if (first_out == null and a.position[0] > -9000) {
            first_out = k;
            try testing.expect(World.distance(a.position, .{ 0, 0, 0 }) < 60);
        }
        if (second_out == null and b.position[0] > -9000) {
            second_out = k;
            // The first is clear of the mouth by then.
            try testing.expectEqual(Duty.none, a.duty);
            try testing.expect(World.distance(b.position, .{ 0, 0, 0 }) < 60);
        }
    }
    // Not before the mouth has opened (1 s).
    try testing.expect(first_out.? >= 9);
    try testing.expect(second_out.? > first_out.?);
    try testing.expectEqual(Duty.none, w.get(ids[1]).?.duty);
    try testing.expect(World.distance(w.get(ids[1]).?.position, .{ 1000, 0, 0 }) < 100);
}

test "wormholes: one kept up by a station collapses with it, its partner too" {
    const hole: ObjectType = .{ .odf = "worm", .kind = .wormhole, .radius = 50, .wormhole_time = 1 };
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .radius = 10, .movement = .{ .max_speed = 100, .accel = 2, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 2);
    defer w.deinit();
    const in = try w.spawn(makeEntity(&hole, 0, .{ 0, 0, 0 }, 0, "in"));
    const out = try w.spawn(makeEntity(&hole, 0, .{ 9000, 0, 0 }, 0, "out"));
    const station = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 3000 }, 0, "station"));
    const s = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, -2000 }, 0, "s"));
    w.linkWormholes(in, out);
    w.get(in).?.wormhole_station = station;
    w.orderWormhole(s, in);
    w.step();
    try testing.expectEqual(Duty.wormhole, w.get(s).?.duty);
    w.get(station).?.alive = false;
    w.step();
    w.step();
    // It takes no more ships at once, and is gone when it has shrunk.
    try testing.expectEqual(Duty.none, w.get(s).?.duty);
    w.orderWormhole(s, in);
    try testing.expectEqual(Duty.none, w.get(s).?.duty);
    try testing.expect(w.get(in).?.alive and w.get(out).?.alive);
    for (0..2 * tick_rate) |_| w.step();
    try testing.expect(!w.get(in).?.alive and !w.get(out).?.alive);
}

test "wormholes: a ship waits for the mouth to open and comes out at the partner" {
    const hole: ObjectType = .{ .odf = "worm", .kind = .wormhole, .radius = 50, .wormhole_time = 2 };
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .radius = 20, .movement = .{ .max_speed = 150, .accel = 2, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 2);
    defer w.deinit();
    const in = try w.spawn(makeEntity(&hole, 0, .{ 0, 0, 0 }, 0, "in"));
    const out = try w.spawn(makeEntity(&hole, 0, .{ 20000, 0, 20000 }, 0, "out"));
    const s = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, -600 }, 0, "s"));
    w.linkWormholes(in, out);
    w.orderWormhole(s, in);
    var opened = false;
    var through = false;
    for (0..20 * tick_rate) |_| {
        w.step();
        if (w.get(in).?.wormhole_state == .opening) opened = true;
        if (w.transits.items.len > 0) through = true;
    }
    try testing.expect(opened and through);
    try testing.expect(World.distance(w.get(s).?.position, .{ 20000, 0, 20000 }) < 400);
    try testing.expectEqual(Duty.none, w.get(s).?.duty);
    // With no one waiting it closes again.
    for (0..10 * tick_rate) |_| w.step();
    try testing.expectEqual(@TypeOf(w.get(in).?.wormhole_state).closed, w.get(in).?.wormhole_state);
}

test "ion storm: forms after the torpedo's flight and harms everything inside" {
    const sp = [_]types.Special{.{ .odf = "gionstm", .kind = .ion_storm, .cost = 100, .range = 700, .need_target = true, .target_location = true, .value = 200, .rate = 70, .duration = 20, .speed = 200 }};
    const launcher: ObjectType = .{ .odf = "k", .kind = .ship, .max_health = 1000, .radius = 20, .max_special_energy = 500, .specials = &sp };
    const victim: ObjectType = .{ .odf = "v", .kind = .ship, .max_health = 5000, .radius = 20 };
    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    const k = try w.spawn(makeEntity(&launcher, 1, .{ 0, 0, 0 }, 0, "k"));
    const v = try w.spawn(makeEntity(&victim, 2, .{ 400, 0, 0 }, 0, "v"));
    const far = try w.spawn(makeEntity(&victim, 2, .{ 400, 0, 1000 }, 0, "far"));
    w.get(k).?.special_energy = 500;
    try testing.expectError(error.OutOfRange, w.useSpecialAt(k, 0, null, .{ 2000, 0, 0 }));
    try w.useSpecialAt(k, 0, null, .{ 400, 0, 0 });
    // Two seconds of flight, then 70 a second.
    for (0..2 * tick_rate) |_| w.step();
    try testing.expectApproxEqAbs(@as(f32, 10000), w.get(v).?.health + w.get(v).?.shields, 1);
    for (0..10 * tick_rate) |_| w.step();
    try testing.expectApproxEqAbs(@as(f32, 10000 - 700), w.get(v).?.health + w.get(v).?.shields, 15);
    try testing.expectApproxEqAbs(@as(f32, 10000), w.get(far).?.health + w.get(far).?.shields, 1);
    for (0..15 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(usize, 0), w.storms.items.len);
}

test "boarding: the boarders' team sees the ship for a while; no beaming to a ship being recycled" {
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .radius = 20, .costs = .{ .crew = 100 }, .range_scan = 100, .movement = .{ .max_speed = 100, .accel = 2, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 4);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 2, .{ 5000, 0, 0 }, 0, "b"));
    w.get(b).?.crew = 100;
    try w.boarding.append(testing.allocator, .{ .target = b, .team = 1, .size = 5, .strength = 1, .timer = 0 });
    w.step();
    try testing.expect(w.get(b).?.seenBy(1));
    for (0..6 * tick_rate) |_| w.step();
    try testing.expect(!w.get(b).?.seenBy(1));
    // Recycling.
    const c = w.get(b).?;
    c.duty = .decommission;
    c.duty_timer = 1;
    w.orderTransport(a, b);
    try testing.expect(w.get(a).?.duty != .transport);
}

test "trading: resources delivered count as traded; goods pay latinum by distance" {
    const station: ObjectType = .{ .odf = "trade", .kind = .trading_station, .max_health = 1000, .radius = 50 };
    const ship: ObjectType = .{ .odf = "cargo", .kind = .ship, .max_health = 100, .radius = 20, .cargo_ship = true, .trade_capacity = 500, .movement = .{ .max_speed = 400, .accel = 5, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    const own = try w.spawn(makeEntity(&station, 1, .{ 0, 0, 0 }, 0, "own"));
    const theirs = try w.spawn(makeEntity(&station, 2, .{ 4000, 0, 0 }, 0, "theirs"));
    const c = try w.spawn(makeEntity(&ship, 1, .{ 100, 0, 0 }, 0, "c"));
    _ = own;
    w.teams[1].latinum = 300;
    w.teams[2].latinum = 0;
    w.setTradeCargo(c, .latinum);
    w.orderTrade(c, theirs);
    // It unloads in the station's dock, as a freighter does, not beside it.
    var docked = false;
    for (0..60 * tick_rate) |_| {
        w.step();
        const e = w.get(c).?;
        if (e.trade_leg == .unloading) {
            try testing.expect(World.distance(e.position, w.unloadDock(w.get(theirs).?).at) < 1);
            docked = true;
        }
    }
    try testing.expect(docked);
    // All 300 latinum went over (the stock ran dry at 300).
    try testing.expectApproxEqAbs(@as(f32, 300), w.traded[1][2][@backingInt(TradeCargo.latinum)], 1);
    try testing.expectApproxEqAbs(@as(f32, 300), w.teams[2].latinum, 1);
    try testing.expectApproxEqAbs(@as(f32, 0), w.teams[1].latinum, 1);
    // Goods: 4000 units apart, different teams: round(400) = 400 latinum,
    // 15% to the station's team.
    try testing.expectApproxEqAbs(@as(f32, 400), World.cargoProfit(w.get(1).?, w.get(theirs).?), 0.01);
    w.setTradeCargo(c, .goods);
    w.orderTrade(c, theirs);
    for (0..90 * tick_rate) |_| w.step();
    try testing.expect(w.teams[1].latinum >= 340 - 1);
    try testing.expect(w.teams[2].latinum >= 300 + 60 - 1);
}

test "missions: switched-off systems and objects a team may not target" {
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .radius = 20, .subsystems = .{ 10, 10, 10, 10, 10 } };
    var w = World.init(testing.allocator, 6);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 2, .{ 100, 0, 0 }, 0, "b"));
    try testing.expect(w.hostile(w.get(a).?, w.get(b).?));
    w.get(b).?.untargetable_by |= 1 << 1;
    try testing.expect(!w.hostile(w.get(a).?, w.get(b).?));
    try testing.expect(w.hostile(w.get(b).?, w.get(a).?));
    w.get(a).?.switched_off |= 1 << @backingInt(types.Subsystem.weapons);
    try testing.expect(w.get(a).?.disabled(.weapons));
    try testing.expect(!w.get(a).?.disabled(.engines));
}

test "trading stations buy and sell, the recycler exchanges; start and end stations" {
    const station: ObjectType = .{ .odf = "trade", .kind = .trading_station, .max_health = 1000, .radius = 50 };
    const recycler: ObjectType = .{ .odf = "recycle", .kind = .shipyard, .max_health = 1000, .recycler = true, .recycle_exchange_rate = 0.7 };
    const ship: ObjectType = .{ .odf = "cargo", .kind = .ship, .max_health = 100, .radius = 20, .cargo_ship = true, .trade_capacity = 500, .movement = .{ .max_speed = 400, .accel = 5, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&station, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&station, 1, .{ 3000, 0, 0 }, 0, "b"));
    const r = try w.spawn(makeEntity(&recycler, 1, .{ 0, 0, 3000 }, 0, "r"));
    w.teams[1] = .{ .latinum = 200, .dilithium = 50, .metal = 150 };
    // Buy: 100 dilithium for 142.9 latinum, once.
    try testing.expectEqual(World.ExchangeResult.done, w.buyResource(a, .dilithium));
    try testing.expectApproxEqAbs(@as(f32, 57.14), w.teams[1].latinum, 0.01);
    try testing.expectEqual(@as(f32, 150), w.teams[1].dilithium);
    try testing.expectEqual(World.ExchangeResult.short_latinum, w.buyResource(a, .metal));
    // Sell: 100 metal for 70 latinum.
    try testing.expectEqual(World.ExchangeResult.done, w.sellResource(a, .metal));
    try testing.expectEqual(@as(f32, 50), w.teams[1].metal);
    try testing.expectApproxEqAbs(@as(f32, 127.14), w.teams[1].latinum, 0.01);
    try testing.expectEqual(World.ExchangeResult.short_metal, w.sellResource(a, .metal));
    // Recycle: 142.9 dilithium into 100 metal.
    try testing.expectEqual(World.ExchangeResult.done, w.recycleResource(r, .metal));
    try testing.expectApproxEqAbs(@as(f32, 7.14), w.teams[1].dilithium, 0.01);
    try testing.expectEqual(@as(f32, 150), w.teams[1].metal);
    try testing.expectEqual(World.ExchangeResult.refused, w.recycleResource(a, .metal));
    // A race that cannot trade buys nothing.
    w.race_crew[1].can_trade = false;
    try testing.expectEqual(World.ExchangeResult.refused, w.buyResource(a, .metal));
    w.race_crew[1].can_trade = true;
    // Start, then end station: then it trades.
    const c = try w.spawn(makeEntity(&ship, 1, .{ 100, 0, 0 }, 0, "c"));
    w.orderTradeStart(c, b);
    try testing.expectEqual(b, w.get(c).?.trade_start);
    try testing.expect(w.get(c).?.trade_leg == .off);
    w.orderTradeEnd(c, a);
    try testing.expectEqual(a, w.get(c).?.trade_goal);
    try testing.expect(w.get(c).?.trade_leg == .to_start);
}

test "a Ferengi cargo ship trades at a station and goes home" {
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.bounds = .{ .{ 0, -100, 0 }, .{ 3000, 100, 3000 } };
    w.ferengi.allowed = false;
    const station: ObjectType = .{ .odf = "ts", .kind = .trading_station, .max_health = 100, .costs = .{ .crew = 10 } };
    const cargo: ObjectType = .{ .odf = "fc", .kind = .ship, .max_health = 100, .costs = .{ .crew = 10 }, .movement = .{ .max_speed = 200 }, .ship_class = "cargo" };
    const st = try w.spawn(makeEntity(&station, 1, .{ 2500, 0, 1500 }, 0, "t"));
    var fc = makeEntity(&cargo, 0, .{ -500, 0, 1500 }, 0, "f");
    fc.ferengi_trade = .{ .home = .{ -500, 0, 1500 } };
    const f = try w.spawn(fc);
    const before = w.teams[1].latinum;
    // Not before the station's first interval has passed.
    var i: usize = 0;
    while (i < 3000 and w.get(st).?.ferengi_visited == 0) : (i += 1) w.step();
    try testing.expect(w.get(st).?.ferengi_visited > ferengi_station_interval);
    // 3000 away: floor(300.5) x 1 (over 3200? no: x 0.2) = 60; 15% stays.
    try testing.expectApproxEqAbs(@as(f32, 9), w.teams[1].latinum - before, 0.01);
    while (i < 6000 and w.get(f).?.ferengi_trade.?.leg != .idle) : (i += 1) w.step();
    try testing.expect(w.get(f).?.ferengi_trade.?.leg == .idle);
    try testing.expect(w.get(f).?.position[0] < 0);
}

test "a Ferengi scavenger tows a derelict off the map" {
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.bounds = .{ .{ 0, -100, 0 }, .{ 1000, 100, 1000 } };
    w.ferengi.allowed = false;
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .costs = .{ .crew = 10 }, .movement = .{ .max_speed = 100 }, .ship_class = "cruiser" };
    const enemy = try w.spawn(makeEntity(&ship, 2, .{ 400, 0, 500 }, 0, "e"));
    const derelict = try w.spawn(makeEntity(&ship, 1, .{ 500, 0, 500 }, 0, "d"));
    w.get(derelict).?.crew = 0;
    // Nobody fires at a derelict.
    try testing.expect(!w.hostile(w.get(enemy).?, w.get(derelict).?));
    var sc = makeEntity(&ship, 0, .{ -500, 0, 500 }, 0, "f");
    sc.salvage = .{ .home = .{ -500, 0, 500 } };
    const f = try w.spawn(sc);
    w.get(f).?.health = 60;
    var i: usize = 0;
    while (i < 3000 and w.get(derelict).?.alive) : (i += 1) w.step();
    try testing.expect(!w.get(derelict).?.alive);
    // Towed off the map, not destroyed.
    try testing.expect(w.get(derelict).?.position[0] < 0);
    try testing.expectEqual(@as(?u32, null), w.get(f).?.salvage.?.target);
    try testing.expectEqual(@as(f32, 100), w.get(f).?.health);
    const r = for (w.log.records.items) |r| {
        if (r.entity == derelict) break r;
    } else return error.NoRecord;
    try testing.expect(r.end.?.kind == .salvaged);
    try testing.expectEqual(@as(u32, 1), w.log.sum(1, false).lost);
}

test "a world saves and loads" {
    const jsonsave = @import("../shell/jsonsave.zig");
    var tbl_types: [2]ObjectType = .{
        .{ .odf = "s", .kind = .ship, .max_health = 100, .costs = .{ .crew = 10 }, .movement = .{ .max_speed = 100 }, .ship_class = "cruiser" },
        .{ .odf = "b", .kind = .starbase, .max_health = 500, .costs = .{ .crew = 10 } },
    };
    const Ctx = struct {
        arena: Allocator,
        gpa: Allocator,
        types: []ObjectType,
        pub fn jsonPtr(self: @This(), comptime T: type, p: *const T) jsonsave.Error!jsonsave.PtrId {
            _ = self;
            if (T == aip.Plan) return error.BadSave;
            if (T != ObjectType) @compileError("pointer to " ++ @typeName(T));
            return .{ .name = p.odf };
        }
        pub fn jsonFromPtr(self: @This(), comptime T: type, id: jsonsave.PtrId) jsonsave.Error!*const T {
            if (T == aip.Plan) return error.BadSave;
            if (T != ObjectType) @compileError("pointer to " ++ @typeName(T));
            if (id != .name) return error.BadSave;
            for (self.types) |*t| if (std.mem.eql(u8, t.odf, id.name)) return t;
            return error.BadSave;
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const ctx: Ctx = .{ .arena = arena_state.allocator(), .gpa = testing.allocator, .types = &tbl_types };

    var a = World.init(testing.allocator, 7);
    defer a.deinit();
    const ship = try a.spawn(makeEntity(&tbl_types[0], 1, .{ 10, 0, 20 }, 0.5, "ent"));
    _ = try a.spawn(makeEntity(&tbl_types[1], 2, .{ 500, 0, 500 }, 0, "base"));
    a.order(ship, .{ 300, 0, 300 });
    for (0..20) |_| a.step();
    a.teams[1].dilithium = 1234;

    // The same world, and it goes on bit for bit the same.
    var jout: std.Io.Writer.Allocating = .init(testing.allocator);
    defer jout.deinit();
    var jw: std.json.Stringify = .{ .writer = &jout.writer };
    try jsonsave.write(&jw, ctx, a);
    var c = World.init(testing.allocator, 1);
    defer c.deinit();
    try jsonsave.readInto(try jsonsave.parse(ctx.arena, jout.written()), ctx, &c);
    try testing.expectEqual(a.hash(), c.hash());
    try testing.expectEqual(@as(usize, 2), c.entities.items.len);
    try testing.expectEqualStrings("ent", c.get(ship).?.label);
    try testing.expect(c.get(ship).?.object_type.? == &tbl_types[0]);
    try testing.expectEqual(@as(f32, 1234), c.teams[1].dilithium);
    for (0..30) |_| {
        a.step();
        c.step();
    }
    try testing.expectEqual(a.hash(), c.hash());
}

test "a ship in the footprint blocks station placement, the builder does not" {
    const station: ObjectType = .{ .odf = "st", .kind = .station, .max_health = 100, .box = .{ -50, 50, -50, 50 }, .footprint_buffer = 20 };
    const ship: ObjectType = .{ .odf = "sh", .kind = .ship, .max_health = 100, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.bounds = .{ .{ -5000, -100, -5000 }, .{ 5000, 100, 5000 } };
    const builder = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 30 }, 0, "b"));
    var g = (try w.placementGrid(testing.allocator)).?;
    defer g.deinit();
    try testing.expect(w.canPlace(&g, &station, .{ 0, 0, 0 }, builder));
    _ = try w.spawn(makeEntity(&ship, 2, .{ 60, 0, 0 }, 0, "other"));
    try testing.expect(!w.canPlace(&g, &station, .{ 0, 0, 0 }, builder));
    try testing.expect(w.canPlace(&g, &station, .{ 1000, 0, 0 }, builder));
}

test "ships path around a station placed in their way" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .radius = 20, .movement = .{ .max_speed = 200, .accel = 2, .turn_rate = 3 } };
    const yard: ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 100, .box = .{ -300, 300, -300, 300 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.bounds = .{ .{ -5000, -1000, -5000 }, .{ 5000, 1000, 5000 } };
    const id = try w.spawn(makeEntity(&ship, 1, .{ -2000, 0, 0 }, std.math.pi / 2.0, "s"));
    try w.buildNav();
    // Built after the planner: the next step notices it.
    _ = try w.spawn(makeEntity(&yard, 2, .{ 0, 0, 0 }, 0, "y"));
    w.step();
    w.order(id, .{ 2000, 0, 0 });
    var ticks: usize = 0;
    var closest: f32 = std.math.inf(f32);
    while (w.get(id).?.goal != null and ticks < 2000) : (ticks += 1) {
        w.step();
        const p = w.get(id).?.position;
        closest = @min(closest, @max(@abs(p[0]), @abs(p[2])));
    }
    try testing.expect(ticks < 2000);
    // Never through the footprint's core.
    try testing.expect(closest > 250);
}

test "a move order goes through a linked wormhole when that is shorter" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .radius = 20, .movement = .{ .max_speed = 300, .accel = 5, .turn_rate = 4 } };
    const hole: ObjectType = .{ .odf = "wh", .kind = .wormhole, .radius = 50, .wormhole_time = 0.5 };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.bounds = .{ .{ -9000, -1000, -9000 }, .{ 9000, 1000, 9000 } };
    const id = try w.spawn(makeEntity(&ship, 1, .{ -8000, 0, 0 }, 0, "s"));
    const a = try w.spawn(makeEntity(&hole, 0, .{ -7500, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&hole, 0, .{ 7500, 0, 0 }, 0, "b"));
    w.linkWormholes(a, b);
    try w.buildNav();
    w.order(id, .{ 8000, 0, 500 });
    try testing.expectEqual(Duty.wormhole, w.get(id).?.duty);
    var went = false;
    var ticks: usize = 0;
    // Stretched near the mouths' centres (ScaleEffectRange).
    var most: f32 = 1;
    while (ticks < 1500) : (ticks += 1) {
        w.step();
        most = @max(most, w.get(id).?.stretch);
        went = went or w.transits.items.len > 0;
        if (went and w.get(id).?.duty != .wormhole and w.get(id).?.goal == null) break;
    }
    try testing.expect(went);
    try testing.expect(most > 1.5 and w.get(id).?.stretch == 1);
    try testing.expect(World.distance(w.get(id).?.position, .{ 8000, 0, 500 }) < 30);
    // Teams the script keeps out of wormholes fly straight.
    w.wormhole_travel[1] = false;
    w.order(id, .{ -8000, 0, 0 });
    try testing.expect(w.get(id).?.duty != .wormhole);
}

test "a colonised planet builds its shield once" {
    const shield: ObjectType = .{ .odf = "pshield", .kind = .planet_shield, .build_time = 2, .costs = .{ .dilithium = 100 }, .planet_shield_points = 800 };
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    try table.map.put(table.arena.allocator(), "pshield", @constCast(&shield));
    const items = [_][]const u8{"pshield"};
    const planet: ObjectType = .{ .odf = "p", .kind = .planet, .max_health = 1000, .radius = 200, .colonizable = true, .build_items = &items, .shield_rate = 5 };

    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    w.setStartingResources(.{ .dilithium = 300 });
    const p = try w.spawn(makeEntity(&planet, 0, .{ 0, 0, 0 }, 0, "p"));
    // No shields until one is built, and nothing to build before colonists land.
    try testing.expectEqual(@as(f32, 0), w.get(p).?.shields);
    try testing.expectError(error.NotABuilder, w.queueBuild(&table, p, "pshield"));
    w.get(p).?.colonized_by = 1;
    w.get(p).?.crew = 10;
    try w.queueBuild(&table, p, "pshield");
    w.step();
    try testing.expectEqual(@as(f32, 200), w.teams[1].dilithium);
    try testing.expectError(error.NotBuildable, w.queueBuild(&table, p, "pshield"));
    for (0..9) |_| w.step();
    try testing.expectEqual(@as(f32, 0), w.get(p).?.shields);
    for (0..11) |_| w.step();
    const e = w.get(p).?;
    try testing.expect(e.planet_shield);
    try testing.expectEqual(@as(f32, 800), e.shields);
    try testing.expectEqual(@as(usize, 1), w.entities.items.len);
    try testing.expectError(error.NotBuildable, w.queueBuild(&table, p, "pshield"));
}

test "developer switches: peace, fast builds" {
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .build_time = 20 };
    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    w.active[1] = true;
    w.active[2] = true;
    const a = makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a");
    const b = makeEntity(&ship, 2, .{ 100, 0, 0 }, 0, "b");
    try testing.expect(w.hostile(&a, &b));
    w.dev.peace = true;
    try testing.expect(!w.hostile(&a, &b) and !w.hostile(&b, &a));
    try testing.expectEqual(@as(f32, 1), (Dev{}).speed());
    try testing.expectEqual(Dev.fast_factor, (Dev{ .fast = true }).speed());
}

test "a colony ship far away finds its way round a big planet below it and colonises" {
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    w.pop_levels = .{ 0, 300, 600, 900, 1200 };
    w.bounds = .{ .{ -6000, -1000, -6000 }, .{ 6000, 1000, 6000 } };
    const planet: ObjectType = .{ .odf = "p", .kind = .planet, .max_health = 1, .radius = 900, .colonizable = true, .civ_level = 2 };
    // Pods that really fly down to the surface.
    const pods = [_]types.Special{.{ .odf = "pod", .effect_class = "ColonizerPod", .kind = .colonize, .range = 1000, .cooldown = 5, .need_target = true, .value = 100, .pod_orbit = 150, .speed = 105 }};
    const colony: ObjectType = .{ .odf = "c", .kind = .ship, .max_health = 100, .radius = 60, .colony_ship = true, .specials = &pods, .costs = .{ .crew = 100 }, .movement = .{ .max_speed = 120, .accel = 1, .turn_rate = 1 } };
    // The planet sits 500 below the ship's plane; the ship starts on
    // the far side of the map, diagonal to it.
    const p = try w.spawn(makeEntity(&planet, 0, .{ 0, -500, 0 }, 0, "p"));
    const c = try w.spawn(makeEntity(&colony, 1, .{ -5000, 0, -5000 }, 0, "c"));
    try w.buildNav();
    w.orderColonize(c, p);
    var circled = false;
    for (0..9000) |_| {
        w.step();
        if (w.get(c).?.colony_circling) circled = true;
        if (w.get(c).?.duty != .colonize) break;
    }
    try testing.expect(circled);
    // The descent starts only once the last pods are down: full sparse.
    try testing.expectEqual(Duty.land, w.get(c).?.duty);
    try testing.expectEqual(@as(usize, 0), w.pods.items.len);
    try testing.expectEqual(@as(i32, 1), w.get(p).?.colonized_by);
    try testing.expect(w.get(p).?.population >= 300 and w.get(p).?.population < 301);
}

test "a colonised planet recrews from and beams for its colonists' team" {
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const planet: ObjectType = .{ .odf = "p", .kind = .planet, .radius = 200, .colonizable = true, .max_crew = 1000, .recrew_rate = 10 };
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_crew = 100 };
    const p = try w.spawn(makeEntity(&planet, 0, .{ 0, 0, 0 }, 0, "p"));
    const s = try w.spawn(makeEntity(&ship, 1, .{ 250, 0, 0 }, 0, "s"));
    const foe = try w.spawn(makeEntity(&ship, 2, .{ 0, 0, 250 }, 0, "foe"));
    w.get(p).?.colonized_by = 1;
    w.get(p).?.crew = 500;
    w.get(s).?.crew = 50;
    w.get(foe).?.crew = 50;
    w.teams[1].crew = 300;

    // Recrewing takes from the colonists' team, not from team 0.
    const nobody = w.teams[0].crew;
    w.recrew(p);
    for (0..10 * 5) |_| w.step();
    try testing.expect(w.get(p).?.crew > 540);
    try testing.expect(w.teams[1].crew < 270);
    try testing.expectEqual(nobody, w.teams[0].crew);
    w.stopRecrew(p);

    // Friends and enemies are its colonists'.
    try testing.expect(w.canBeamTo(w.get(p).?, w.get(s).?));
    w.get(foe).?.shields = 100;
    try testing.expect(!w.canBeamTo(w.get(p).?, w.get(foe).?));
    w.orderTransport(p, s);
    for (0..10 * 20) |_| w.step();
    try testing.expect(w.get(s).?.crew > 50);

    // It cannot be decommissioned.
    w.get(p).?.can_decommission = true;
    w.orderDecommission(p);
    try testing.expect(w.get(p).?.duty != .decommission);
}

test "a colonised planet grows from the sparse level and gives its team crew" {
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.pop_levels = .{ 0, 1000, 2000, 3000, 4000 };
    w.crew_rate[1] = 3;
    const planet: ObjectType = .{ .odf = "p", .kind = .planet, .radius = 200, .colonizable = true, .civ_level = 2 };
    const p = try w.spawn(makeEntity(&planet, 0, .{ 0, 0, 0 }, 0, "p"));
    const q = try w.spawn(makeEntity(&planet, 0, .{ 5000, 0, 0 }, 0, "q"));
    w.get(p).?.colonized_by = 1;
    w.get(p).?.crew = 10;
    w.get(p).?.population = 1000;
    // Below sparse: no growth (but crew all the same).
    w.get(q).?.colonized_by = 1;
    w.get(q).?.crew = 10;
    w.get(q).?.population = 500;
    const crew0 = w.teams[1].crew;
    for (0..10 * 60) |_| w.step();
    // 3 x 1 x 0.2 x (1000/2000 x 4 + 1) x 0.2 = 0.36 a second at first.
    const pop = w.get(p).?.population;
    try testing.expect(pop > 1000 + 0.36 * 60 * 0.99 and pop < 2000);
    try testing.expectEqual(@as(f32, 500), w.get(q).?.population);
    try testing.expect(w.teams[1].crew > crew0);
    // It stops at the planet's most.
    w.get(p).?.population = 1999.9;
    for (0..100) |_| w.step();
    try testing.expectEqual(@as(f32, 2000), w.get(p).?.population);
}

test "map stations keep their saved crew" {
    const crew_bits = std.mem.toBytes(@as(u32, @bitCast(@as(f32, 800))));
    const zero = std.mem.toBytes(@as(u32, 0));
    const vals = [_]bzn.Value{
        .{ .tag = .u32, .data = &zero }, .{ .tag = .u32, .data = &zero }, .{ .tag = .u32, .data = &zero },
        .{ .tag = .f32, .data = &zero }, .{ .tag = .f32, .data = &zero }, .{ .tag = .f32, .data = &crew_bits },
    };
    var o: bzn.Object = .{ .odf = "base", .sequence = 0, .position = .{ 0, 0, 0 }, .team = 1, .label = "b", .handle = 0, .transform = @splat(0), .payload = &vals };
    try testing.expectEqual(@as(?f32, 800), mapCrew(o));
    o.payload = vals[0..5];
    try testing.expectEqual(@as(?f32, null), mapCrew(o));
}

test "map ships keep their saved crew, none making them derelict" {
    const half = std.mem.toBytes(@as(u32, @bitCast(@as(f32, 40))));
    const zero = std.mem.toBytes(@as(u32, 0));
    const vals = [_]bzn.Value{ .{ .tag = .f32, .data = &zero }, .{ .tag = .f32, .data = &half } };
    const o: bzn.Object = .{ .odf = "s", .sequence = 0, .position = .{ 0, 0, 0 }, .team = 1, .label = "s", .handle = 0, .transform = @splat(0), .payload = &vals };
    try testing.expectEqual(@as(?f32, 40), mapShipCrew(o));
    const wreck = [_]bzn.Value{ .{ .tag = .f32, .data = &zero }, .{ .tag = .f32, .data = &zero } };
    var w_o = o;
    w_o.payload = &wreck;
    try testing.expectEqual(@as(?f32, 0), mapShipCrew(w_o));
    w_o.payload = wreck[0..1];
    try testing.expectEqual(@as(?f32, null), mapShipCrew(w_o));
}

test "map craft keep their saved hull and its maximum" {
    const bits = struct {
        fn of(comptime x: f32) [4]u8 {
            return std.mem.toBytes(@as(u32, @bitCast(x)));
        }
    }.of;
    const zero = std.mem.toBytes(@as(u32, 0));
    const seventh = bits(1.0 / 7.0);
    const cur = bits(50);
    const max = bits(350);
    const name: [32]u8 = @splat(0);
    var vals = [_]bzn.Value{
        .{ .tag = .f32, .data = &zero },    .{ .tag = .chars, .data = &name }, .{ .tag = .byte, .data = &.{1} },
        .{ .tag = .i32, .data = &zero },    .{ .tag = .i32, .data = &zero },   .{ .tag = .byte, .data = &.{0} },
        .{ .tag = .f32, .data = &seventh }, .{ .tag = .f32, .data = &cur },    .{ .tag = .f32, .data = &max },
    };
    const o: bzn.Object = .{ .odf = "s", .sequence = 0, .position = .{ 0, 0, 0 }, .team = 1, .label = "s", .handle = 0, .transform = @splat(0), .payload = &vals };
    try testing.expectApproxEqAbs(@as(f32, 1.0 / 7.0), mapHull(o).?.fraction, 1e-6);
    try testing.expectEqual(@as(f32, 350), mapHull(o).?.max);
    // Undamaged, and without a hull.
    vals[6].data = &comptime bits(1);
    try testing.expectEqual(MapHull{ .fraction = 1, .max = 350 }, mapHull(o).?);
    vals[6].data = &zero;
    try testing.expectEqual(@as(f32, 1), mapHull(o).?.fraction);
    vals[8].data = &zero;
    try testing.expectEqual(@as(?MapHull, null), mapHull(o));
}

test "an object's own maximum hull replaces its class's" {
    const t: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 720, .can_repair = true };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const id = try w.spawn(makeEntity(&t, 1, .{ 0, 0, 0 }, 0, "s"));
    const e = w.get(id).?;
    try testing.expectEqual(@as(f32, 720), e.maxHull());
    e.max_health = 350;
    e.max_shields = 350;
    e.health = 349;
    try testing.expect(repair_mod.needsRepair(e));
    // Repairs stop at its own maximum.
    for (0..200) |_| _ = w.dryDock(e, 1);
    try testing.expectEqual(@as(f32, 350), e.health);
    try testing.expect(!repair_mod.needsRepair(e));
    // A new team gives it its class's shields, not its class's hull.
    try testing.expectEqual(@as(f32, 350), w.maxShields(e));
    World.classShields(e);
    try testing.expectEqual(@as(f32, 720), w.maxShields(e));
    try testing.expectEqual(@as(f32, 350), e.maxHull());
}

test "a full freighter weighs distance against the queue at each station" {
    const freighter: ObjectType = .{ .odf = "fr", .kind = .ship, .max_health = 100, .radius = 20, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 }, .miner = .{ .capacity = .{ 100, 0, 0, 0 } } };
    const station: ObjectType = .{ .odf = "st", .kind = .mining, .max_health = 1000, .radius = 80, .dock_rates = .{ 20, 0, 0, 0 } };
    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    const near = try w.spawn(makeEntity(&station, 1, .{ 300, 0, 0 }, 0, "near"));
    const far = try w.spawn(makeEntity(&station, 1, .{ -1100, 0, 0 }, 0, "far"));
    const f = try w.spawn(makeEntity(&freighter, 1, .{ 0, 0, 0 }, 0, "f"));
    const ctx: World.DockCtx = .{ .team = 1, .kind = .dilithium };
    // Nobody waiting: the nearer one (2 s against 10 s away).
    try testing.expectEqual(@as(?u32, near), mining_mod.bestDock(&w, w.get(f).?, ctx));
    // Two freighters in its line add 5 s each: 12 s, so the far one.
    for (0..2) |i| {
        const q = try w.spawn(makeEntity(&freighter, 1, .{ 300, 0, 200 + 50 * @as(f32, @floatFromInt(i)) }, 0, "q"));
        w.get(q).?.dock = near;
        w.get(q).?.dock_stage = 1;
        w.get(q).?.mine_state = .to_dock;
    }
    try testing.expectEqual(@as(?u32, far), mining_mod.bestDock(&w, w.get(f).?, ctx));
}

test "one freighter mines a moon at a time; the other waits its turn" {
    const freighter: ObjectType = .{ .odf = "fr", .kind = .ship, .max_health = 100, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 }, .miner = .{ .capacity = .{ 100, 0, 0, 0 } } };
    const moon: ObjectType = .{ .odf = "moon", .kind = .other, .resource = .{ .amounts = .{ 10000, 0, 0, 0 }, .mining_rate = 10, .infinite = false } };
    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    const mn = try w.spawn(.{ .id = 0, .odf = "moon", .label = "m", .team = 0, .position = .{ 0, 0, 1000 }, .heading = 0, .movement = .{}, .object_type = &moon, .left = .{ 10000, 0, 0, 0 } });
    var a = makeEntity(&freighter, 1, .{ 0, 0, 0 }, 0, "a");
    a.mine_state = .to_moon;
    a.moon = mn;
    var b = makeEntity(&freighter, 1, .{ 50, 0, 0 }, 0, "b");
    b.mine_state = .to_moon;
    b.moon = mn;
    const ia = try w.spawn(a);
    const ib = try w.spawn(b);
    var both_mining = false;
    var saw_wait = false;
    for (0..600) |_| {
        w.step();
        const ea = w.get(ia).?;
        const eb = w.get(ib).?;
        const ma = ea.mine_state == .mining and !ea.mine_waiting;
        const mb = eb.mine_state == .mining and !eb.mine_waiting;
        if (ma and mb) both_mining = true;
        if (ea.mine_waiting or eb.mine_waiting) saw_wait = true;
    }
    try testing.expect(!both_mining);
    try testing.expect(saw_wait);
}

test "a newly built mining station comes with a freighter that goes mining" {
    const freighter: ObjectType = .{ .odf = "fr", .kind = .ship, .max_health = 100, .costs = .{ .crew = 20 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 }, .miner = .{ .capacity = .{ 100, 0, 0, 0 } } };
    const station: ObjectType = .{ .odf = "mst", .kind = .mining, .max_health = 1000, .build_time = 1, .costs = .{ .crew = 150 }, .freighter_name = "fr", .dock_rates = .{ 20, 0, 0, 0 } };
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    try table.map.put(table.arena.allocator(), "fr", @constCast(&freighter));
    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    w.table = &table;
    var st = makeEntity(&station, 1, .{ 0, 0, 0 }, 0, "s");
    st.construction = 1;
    const sid = try w.spawn(st);
    w.freeFreighter(w.get(sid).?);
    w.step();
    try testing.expectEqual(@as(usize, 2), w.entities.items.len);
    const f = w.entities.items[1];
    try testing.expectEqualStrings("fr", f.odf);
    try testing.expectEqual(@as(i32, 1), f.team);
    try testing.expect(f.mine_state != .off);
    try testing.expectEqual(@as(f32, 130), w.get(sid).?.crew);
}

test "research: a pod is researched once per station" {
    var db = @import("../formats/odf.zig").Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    const pod: ObjectType = .{ .odf = "pod1", .kind = .station, .max_health = 100, .build_time = 1, .research_pod = true };
    const items = [_][]const u8{"pod1"};
    const station: ObjectType = .{ .odf = "lab", .kind = .research, .max_health = 500, .build_items = &items };
    for ([_]*const ObjectType{ &pod, &station }) |t| try table.map.put(table.arena.allocator(), t.odf, @constCast(t));
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.table = &table;
    const a = try w.spawn(makeEntity(&station, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&station, 1, .{ 2000, 0, 0 }, 0, "b"));
    try w.queueBuild(&table, a, "pod1");
    // Not twice while it is being researched.
    try testing.expectError(error.NotBuildable, w.queueBuild(&table, a, "pod1"));
    for (0..40) |_| w.step();
    try testing.expect(w.podResearched(a, &pod));
    // Done: not again at this station; another station can still.
    try testing.expectError(error.NotBuildable, w.queueBuild(&table, a, "pod1"));
    try w.queueBuild(&table, b, "pod1");
    // Attached: it sits on the station (no model here: its centre) and
    // goes with it.
    var pod_id: u32 = 0;
    for (w.entities.items) |e| if (e.alive and e.research_station == a) {
        pod_id = e.id;
    };
    try testing.expectEqual(w.get(a).?.position, w.get(pod_id).?.position);
    w.destroy(w.get(a).?);
    w.step();
    try testing.expect(!w.get(pod_id).?.alive);
}

test "special weapons wait for their research (Weapon::IsAvailable)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tree: tt.TechTree = .{};
    try tt.parse(arena_state.allocator(), &tree, "t.tt", "regen.odf 1 pod.odf\npod.odf 0\n", null);
    const specials = [_]types.Special{.{ .odf = "regen", .kind = .regeneration, .cost = 10, .value = 30 }};
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .max_special_energy = 100, .specials = &specials, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const pod: ObjectType = .{ .odf = "pod", .kind = .station, .max_health = 100 };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.tech = &tree;
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    w.get(a).?.special_energy = 100;
    w.get(a).?.health = 50;
    try testing.expectError(error.NotReady, w.useSpecial(a, 0, null));
    _ = try w.spawn(makeEntity(&pod, 1, .{ 500, 0, 0 }, 0, "pod"));
    try w.useSpecial(a, 0, null);
    try testing.expectEqual(@as(f32, 80), w.get(a).?.health);
}

test "species 8472: an embryo turns into what it builds, the mothership builds on the move" {
    const scout: ObjectType = .{ .odf = "scout", .kind = .ship, .max_health = 100, .build_time = 2, .costs = .{ .biomatter = 50 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    try table.map.put(table.arena.allocator(), "scout", @constCast(&scout));
    const items = [_][]const u8{"scout"};
    const embryo: ObjectType = .{ .odf = "embryo", .kind = .ship, .max_health = 50, .evolver = true, .build_items = &items, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    const mother: ObjectType = .{ .odf = "mother", .kind = .ship, .max_health = 500, .builder_ship = true, .build_items = &items, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    w.setStartingResources(.{ .biomatter = 200 });
    const em = try w.spawn(makeEntity(&embryo, 1, .{ 100, 0, 100 }, 1, "e"));
    const mo = try w.spawn(makeEntity(&mother, 1, .{ 1000, 0, 0 }, 0, "m"));
    try w.queueBuild(&table, em, "scout");
    try testing.expectError(error.QueueFull, w.queueBuild(&table, em, "scout"));
    try w.queueBuild(&table, mo, "scout");
    w.order(em, .{ 2000, 0, 2000 });
    for (0..30) |_| w.step();
    try testing.expect(!w.get(em).?.alive);
    var scouts: usize = 0;
    for (w.entities.items) |e| if (e.alive and std.mem.eql(u8, e.odf, "scout")) {
        scouts += 1;
        if (e.position[0] < 500) try testing.expectEqual(@as(f32, 100), e.position[0]);
    };
    try testing.expectEqual(@as(usize, 2), scouts);
    try testing.expectEqual(@as(f32, 100), w.teams[1].biomatter);
}

test "a passive embryo goes to the site picked for a station and evolves there, if it is clear" {
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    const lab: ObjectType = .{ .odf = "lab", .kind = .research, .max_health = 500, .build_time = 1, .box = .{ -50, 50, -50, 50 }, .footprint_buffer = 20, .costs = .{ .biomatter = 50 } };
    const transmuter: ObjectType = .{ .odf = "transmuter", .kind = .ship, .max_health = 50, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    try table.map.put(table.arena.allocator(), "lab", @constCast(&lab));
    const items = [_][]const u8{"lab"};
    const embryo: ObjectType = .{ .odf = "embryo", .kind = .ship, .max_health = 50, .evolver = true, .build_items = &items, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    const ship: ObjectType = .{ .odf = "sh", .kind = .ship, .max_health = 100, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    // Stations are placed; ships (the transmuter) grow where it is.
    try testing.expect(World.evolvesAtSite(&embryo, &lab));
    try testing.expect(!World.evolvesAtSite(&embryo, &transmuter));
    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    w.bounds = .{ .{ -5000, -100, -5000 }, .{ 5000, 100, 5000 } };
    w.setStartingResources(.{ .biomatter = 200 });
    const em = try w.spawn(makeEntity(&embryo, 1, .{ 0, 0, 0 }, 0, "e"));
    try w.orderConstruct(&table, em, "lab", .{ 0, 0, 800 });
    // Nothing paid before it gets there.
    for (0..2 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(f32, 200), w.teams[1].biomatter);
    var lab_at: ?[3]f32 = null;
    for (0..40 * tick_rate) |_| {
        w.step();
        for (w.entities.items) |e| if (e.alive and std.mem.eql(u8, e.odf, "lab")) {
            lab_at = e.position;
        };
        if (lab_at != null) break;
    }
    try testing.expect(lab_at != null);
    try testing.expectEqual(@as(f32, 0), lab_at.?[0]);
    try testing.expectEqual(@as(f32, 800), lab_at.?[2]);
    try testing.expect(!w.get(em).?.alive);
    try testing.expectEqual(@as(f32, 150), w.teams[1].biomatter);
    // A site taken by another ship by the time it arrives: the voice
    // says so and the embryo stays an embryo.
    const em2 = try w.spawn(makeEntity(&embryo, 1, .{ 2000, 0, 0 }, 0, "e2"));
    _ = try w.spawn(makeEntity(&ship, 2, .{ 2030, 0, 600 }, 0, "blocker"));
    try w.orderConstruct(&table, em2, "lab", .{ 2000, 0, 600 });
    var refused = false;
    for (0..40 * tick_rate) |_| {
        w.step();
        for (w.announcements.items) |an| if (an.topic == .CantBuildThere) {
            refused = true;
        };
        if (refused) break;
    }
    try testing.expect(refused);
    for (0..5 * tick_rate) |_| w.step();
    try testing.expect(w.get(em2).?.alive);
    try testing.expect(w.get(em2).?.job == null);
    try testing.expectEqual(@as(usize, 0), w.get(em2).?.queueLen());
    try testing.expectEqual(@as(f32, 150), w.teams[1].biomatter);
}

test "a new ship slides out of its shipyard, then goes to the rally point" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .build_time = 1, .radius = 20, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    try table.map.put(table.arena.allocator(), "ship", @constCast(&ship));
    const yard_items = [_][]const u8{"ship"};
    const yard: ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 1000, .radius = 100, .build_items = &yard_items };
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    const y = try w.spawn(makeEntity(&yard, 1, .{ 0, 0, 0 }, 0, "y"));
    w.get(y).?.rally = .{ 1000, 0, 1000 };
    try w.queueBuild(&table, y, "ship");
    var s: ?u32 = null;
    for (0..30) |_| {
        w.step();
        if (w.entities.items.len > 1) {
            s = w.entities.items[1].id;
            break;
        }
    }
    const e = w.get(s.?).?;
    // Made 1.5 radii out in front (no model), on its way out.
    try testing.expect(e.exit_from == y);
    try testing.expect(e.position[2] > 140 and e.position[2] < 160 + 250 * dt);
    try testing.expectEqual(@as(?[3]f32, null), e.goal);
    // Out past 150 + 1.1 x (20 + 100), then off to the rally point.
    for (0..10) |_| w.step();
    try testing.expectEqual(@as(u32, 0), e.exit_from);
    try testing.expect(e.position[2] >= 282);
    try testing.expect(e.goal != null);
    try testing.expectApproxEqAbs(@as(f32, 1000), e.goal.?[0], 0.01);
}

test "builds wait for resources: a queue starts when paid, a constructor checks on arrival" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .build_time = 1, .costs = .{ .metal = 300 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    const station: ObjectType = .{ .odf = "station", .kind = .mining, .max_health = 1000, .build_time = 5, .costs = .{ .latinum = 500 } };
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    try table.map.put(table.arena.allocator(), "ship", @constCast(&ship));
    try table.map.put(table.arena.allocator(), "station", @constCast(&station));
    const yard_items = [_][]const u8{"ship"};
    const yard: ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 1000, .build_items = &yard_items };
    const c_items = [_][]const u8{"station"};
    const constructor: ObjectType = .{ .odf = "constructor", .kind = .ship, .max_health = 100, .build_items = &c_items, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    w.setStartingResources(.{ .metal = 100, .latinum = 100 });
    const y = try w.spawn(makeEntity(&yard, 1, .{ 0, 0, 0 }, 0, "y"));
    const c = try w.spawn(makeEntity(&constructor, 1, .{ 0, 0, 500 }, 0, "c"));

    try w.queueBuild(&table, y, "ship");
    w.step();
    try testing.expectEqual(@as(usize, 1), w.shortfalls.items.len);
    try testing.expectEqual(.metal, w.shortfalls.items[0].what);
    // Said once: the retries announce nothing more.
    var again: usize = 0;
    for (0..20) |_| {
        w.step();
        again += w.shortfalls.items.len;
    }
    try testing.expectEqual(@as(usize, 0), again);
    try testing.expectEqual(@as(usize, 2), w.entities.items.len);
    w.teams[1].metal = 300;
    for (0..20) |_| w.step();
    try testing.expectEqual(@as(usize, 3), w.entities.items.len);
    try testing.expectEqual(@as(f32, 0), w.teams[1].metal);

    try w.orderConstruct(&table, c, "station", .{ 0, 0, 900 });
    var said = false;
    for (0..200) |_| {
        w.step();
        for (w.shortfalls.items) |sf| if (sf.what == .latinum) {
            said = true;
        };
    }
    try testing.expect(said);
    try testing.expect(w.get(c).?.job == null);
    try testing.expectEqual(@as(usize, 3), w.entities.items.len);
}

test "to the death: out without crafts, allies win together" {
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .costs = .{ .crew = 10 } };
    const rock: ObjectType = .{ .odf = "p", .kind = .planet, .max_health = 100 };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    for (&w.active, 0..) |*a, i| a.* = i >= 1 and i <= 3;
    var sides: [economy.max_teams]u8 = undefined;
    for (&sides, 0..) |*sd, i| sd.* = @intCast(i);
    w.setAlliances(&sides);
    w.to_the_death = true;
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 2, .{ 5000, 0, 0 }, 0, "b"));
    const c = try w.spawn(makeEntity(&ship, 3, .{ -5000, 0, 0 }, 0, "c"));
    // A planet of team 3 keeps nobody in.
    _ = try w.spawn(makeEntity(&rock, 3, .{ 0, 0, 5000 }, 0, "r"));
    w.step();
    try testing.expectEqual(@as(u16, 0b1110), w.alive_teams);
    try testing.expect(!w.game_over);
    // A derelict is no craft that counts.
    w.get(c).?.crew = 0;
    w.step();
    try testing.expectEqual(@as(u16, 0b0110), w.alive_teams);
    try testing.expect(!w.game_over);
    // 1 and 2 allied: they win together.
    sides[2] = 1;
    w.setAlliances(&sides);
    w.step();
    try testing.expect(w.game_over);
    try testing.expectEqual(@as(u16, 0b0110), w.victors);
    // Over is over.
    w.destroy(w.get(b).?);
    w.step();
    try testing.expectEqual(@as(u16, 0b0110), w.victors);
    _ = a;
}

test "instant action options: costs, build time, cease fire, mothership, specials" {
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100, .build_time = 10, .costs = .{ .dilithium = 101 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const base: ObjectType = .{ .odf = "b", .kind = .starbase, .max_health = 100, .build_time = 10 };
    const mother: ObjectType = .{ .odf = "8472_mothership.odf", .kind = .ship, .max_health = 100, .build_time = 10, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    w.unit_cost_scale = 0.5;
    w.cost_factor[2] = 1.5;
    // trunc(101 x 0.5) and trunc(101 x 0.75).
    try testing.expectEqual(@as(f32, 50), w.teamCost(1, &ship).dilithium);
    try testing.expectEqual(@as(f32, 75), w.teamCost(2, &ship).dilithium);
    // Ship Build Time: ships only, not stations or the mothership.
    w.ship_build_scale = 2;
    try testing.expectEqual(w.buildRate(1, &base) / 2, w.buildRate(1, &ship));
    try testing.expectEqual(w.buildRate(1, &base), w.buildRate(1, &mother));
    // Cease fire: nobody keeps a target until it is over.
    w.cease_fire_until = 1;
    w.cease_fire_over = false;
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 2, .{ 100, 0, 0 }, 0, "b"));
    w.orderAttack(a, b);
    w.step();
    try testing.expect(w.get(a).?.attack == null);
    for (0..20) |_| w.step();
    try testing.expect(!w.ceaseFire());
    // A locked mothership takes no orders.
    w.mothers_move = false;
    const m = try w.spawn(makeEntity(&mother, 3, .{ 0, 0, 1000 }, 0, "m"));
    w.order(m, .{ 500, 0, 1000 });
    try testing.expect(w.get(m).?.goal == null);
    // Special weapons not automatic: none, and it stays so.
    w.auto_special = false;
    const c = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 2000 }, 0, "c"));
    try testing.expectEqual(SpecialAutonomy.none, w.get(c).?.special_autonomy);
    w.setSpecialAutonomy(c, .high);
    try testing.expectEqual(SpecialAutonomy.none, w.get(c).?.special_autonomy);
}

test "comm panel: allies give resources and crafts" {
    const ship: ObjectType = .{ .odf = "s", .kind = .ship, .max_health = 100 };
    const items = [_][]const u8{"s"};
    const rig: ObjectType = .{ .odf = "c", .kind = .ship, .max_health = 100, .build_items = &items };
    const base: ObjectType = .{ .odf = "b", .kind = .starbase, .max_health = 100 };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    for (&w.active, 0..) |*a, i| a.* = i >= 1 and i <= 3;
    // 1 and 2 on a side, 3 apart; 1 federation, 2 Species 8472, 3 Borg.
    w.setAlliances(&.{ 0, 1, 1, 3 });
    w.team_race[1] = raceIndex("federation");
    w.team_race[2] = raceIndex("species8472");
    w.team_race[3] = raceIndex("borg");
    w.teams[1] = .{ .dilithium = 500, .metal = 400, .crew = 100, .latinum = 50 };
    w.teams[2] = .{ .biomatter = 1000 };
    w.instant_trade = true;
    // Never more than the giver has.
    try testing.expectEqual(@as(f32, 0), w.giveResource(1, 3, .dilithium, 100));
    // Crew and metal reach 8472 as half as much biomatter; dilithium not at all.
    try testing.expectEqual(@as(f32, 400), w.giveResource(1, 2, .metal, 1000));
    try testing.expectEqual(@as(f32, 0), w.teams[1].metal);
    try testing.expectEqual(@as(f32, 1200), w.teams[2].biomatter);
    try testing.expectEqual(@as(f32, 0), w.giveResource(1, 2, .dilithium, 100));
    try testing.expectEqual(@as(f32, 500), w.teams[1].dilithium);
    // Biomatter reaches the federation as a quarter metal and a quarter dilithium.
    try testing.expectEqual(@as(f32, 200), w.giveResource(2, 1, .biomatter, 200));
    try testing.expectEqual(@as(f32, 550), w.teams[1].dilithium);
    try testing.expectEqual(@as(f32, 50), w.teams[1].metal);
    // Neutral will do; latinum is not for the Borg.
    w.neutral[1][3] = true;
    w.neutral[3][1] = true;
    try testing.expectEqual(@as(f32, 100), w.giveResource(1, 3, .dilithium, 100));
    try testing.expectEqual(@as(f32, 0), w.giveResource(1, 3, .latinum, 10));
    // Convoy trade: no giving resources.
    w.instant_trade = false;
    try testing.expectEqual(@as(f32, 0), w.giveResource(1, 2, .crew, 10));

    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const c = try w.spawn(makeEntity(&rig, 1, .{ 0, 0, 0 }, 0, "c"));
    const b = try w.spawn(makeEntity(&base, 1, .{ 0, 0, 0 }, 0, "b"));
    const other = try w.spawn(makeEntity(&ship, 3, .{ 0, 0, 0 }, 0, "o"));
    // Builders, starbases and other teams' crafts stay.
    try testing.expectEqual(@as(usize, 1), w.giveUnits(1, 2, &.{ a, c, b, other }));
    try testing.expectEqual(@as(i32, 2), w.get(a).?.team);
    try testing.expectEqual(@as(i32, 1), w.get(c).?.team);
    try testing.expectEqual(@as(i32, 1), w.get(b).?.team);
    try testing.expectEqual(@as(i32, 3), w.get(other).?.team);
    // Not to an enemy, nor with Give Units off.
    w.neutral[1][3] = false;
    try testing.expectEqual(@as(usize, 0), w.giveUnits(1, 3, &.{c}));
    w.allow_give = false;
    try testing.expectEqual(@as(usize, 0), w.giveUnits(2, 1, &.{a}));
}

test "repair goes to the facility reached and free soonest (GetFastestRepairFacility)" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 500, .radius = 20, .movement = .{ .max_speed = 150, .accel = 2, .turn_rate = 3 } };
    const yard: ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 1000, .radius = 100, .repair_facility = true };
    var w = World.init(testing.allocator, 6);
    defer w.deinit();
    const near = try w.spawn(makeEntity(&yard, 1, .{ 0, 0, 0 }, 0, "near"));
    const far = try w.spawn(makeEntity(&yard, 1, .{ 1200, 0, 0 }, 0, "far"));
    _ = try w.spawn(makeEntity(&yard, 2, .{ 500, 0, 0 }, 0, "theirs"));
    const a = try w.spawn(makeEntity(&ship, 1, .{ 400, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 1, .{ 400, 0, 50 }, 0, "b"));
    w.get(a).?.health = 300;
    w.get(b).?.health = 300;
    // Near: (400 - 120) / 150 < 2 s; far: (800 - 120) / 150 < 5 s.
    w.orderRepair(a);
    try testing.expectEqual(near, w.get(a).?.duty_target);
    // With one ship queued there, the near one costs 5 s more.
    w.orderRepair(b);
    try testing.expectEqual(far, w.get(b).?.duty_target);
}

test "a craft with less than one crew member left is derelict (Craft::CheckDerelict)" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 500, .radius = 20, .max_crew = 100, .costs = .{ .crew = 100 }, .movement = .{ .max_speed = 150, .accel = 2, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 2);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    w.get(a).?.crew = 0.6;
    w.step();
    try testing.expectEqual(@as(f32, 0), w.get(a).?.crew);
    try testing.expect(w.get(a).?.crewless());
}

test "an enemy station with no crew left drops its shields and can be beamed to and captured" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .race = "federation", .max_health = 100, .max_crew = 100, .assault = true, .costs = .{ .crew = 100 }, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const station: ObjectType = .{ .odf = "base", .kind = .station, .max_health = 1000, .costs = .{ .crew = 300 } };
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 1, .{ 100, 0, 0 }, 0, "b"));
    const s1 = try w.spawn(makeEntity(&station, 2, .{ 0, 0, 300 }, 0, "s1"));
    const s2 = try w.spawn(makeEntity(&station, 2, .{ 300, 0, 300 }, 0, "s2"));
    w.get(s1).?.crew = 0.5;
    w.get(s2).?.crew = 0.5;
    w.step();
    // Craft::CheckDerelict: no crew, and its shields are gone.
    try testing.expect(w.get(s1).?.crewless());
    try testing.expectEqual(@as(f32, 0), w.get(s1).?.shields);
    try testing.expect(w.canBeamTo(w.get(a).?, w.get(s1).?));
    // The transport order takes it.
    w.orderTransport(a, s1);
    // So does the capture order.
    w.orderCapture(b, s2);
    for (0..10 * tick_rate) |_| w.step();
    try testing.expectEqual(@as(i32, 1), w.get(s1).?.team);
    try testing.expectEqual(@as(i32, 1), w.get(s2).?.team);
    try testing.expect(w.get(s1).?.crew >= 1 and w.get(s2).?.crew >= 1);
}

test "a ship losing its crew while being recycled is destroyed, not derelict" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 500, .radius = 20, .max_crew = 100, .costs = .{ .crew = 100 }, .movement = .{ .max_speed = 150, .accel = 2, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 2);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    w.get(a).?.duty = .decommission;
    w.get(a).?.duty_timer = 3;
    w.get(a).?.crew = 0.5;
    w.step();
    try testing.expect(!w.get(a).?.alive);
}

test "attack patterns: circle on its radius, cloverleaf round a lobe, flyby past the target" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 500, .radius = 20, .movement = .{ .max_speed = 150, .accel = 2, .turn_rate = 3 } };
    const big: ObjectType = .{ .odf = "base", .kind = .starbase, .max_health = 5000, .radius = 100 };
    var w = World.init(testing.allocator, 2);
    defer w.deinit();
    const t = try w.spawn(makeEntity(&big, 2, .{ 0, 0, 0 }, 0, "t"));
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 900 }, 0, "a"));
    const e = w.get(a).?;
    // Circle: radius min(range, 10 x 100), at least 200; range here 0 -> 50.
    const p = w.circlePoint(e, w.get(t).?.position, 300);
    try testing.expectApproxEqAbs(@as(f32, 300), World.distance(p, .{ 0, 0, 0 }), 0.01);
    // A quarter turn round from straight out (z) is off to the side.
    try testing.expect(@abs(p[0]) > 200);
    e.attack_mode = .flyby;
    w.maneuver(e, w.get(t).?);
    const g = e.goal.?;
    // Beside the target, min(range, 2 x both radii) = 50 off to a side,
    // then 0.8 x the range (40) on: level with it, 50 to the side.
    try testing.expect(@abs(g[0]) > 45 and @abs(g[2]) < 20);
}

test "computer ships go for repair by shields and crew, not hull (mAIShouldRepair)" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 500, .radius = 20, .max_crew = 100, .costs = .{ .crew = 100 }, .can_repair = true, .movement = .{ .max_speed = 150, .accel = 2, .turn_rate = 3 } };
    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    w.teams[1].crew = 500;
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const e = w.get(a).?;
    e.shields = 500;
    e.crew = 100;
    // Hull alone: no.
    e.health = 50;
    try testing.expect(!w.aiShouldRepair(e));
    // Idle with shields below retreatStrength (0.25): yes.
    e.shields = 100;
    try testing.expect(w.aiShouldRepair(e));
    // Fighting: only while hit in the last second.
    e.attack = a;
    w.tick = 100;
    e.last_hit_tick = 50;
    try testing.expect(!w.aiShouldRepair(e));
    e.last_hit_tick = 95;
    try testing.expect(w.aiShouldRepair(e));
    // Crew below crewRetreatRatio (0.15) with 100 team crew to give.
    e.shields = 500;
    e.crew = 10;
    try testing.expect(w.aiShouldRepair(e));
    w.teams[1].crew = 50;
    try testing.expect(!w.aiShouldRepair(e));
}

test "research upgrade pods change the team's shields, speed and scan range while they stand" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 400, .radius = 20, .range_scan = 500, .movement = .{ .max_speed = 100, .accel = 2, .turn_rate = 3 } };
    const shield_pod: ObjectType = .{ .odf = "p1", .kind = .other, .max_health = 100, .ship_upgrade = true, .upgrade_level = 3, .upgrade_system = 0, .upgrade_multiplier = 1.5 };
    const engine_pod: ObjectType = .{ .odf = "p2", .kind = .other, .max_health = 100, .ship_upgrade = true, .upgrade_level = 1, .upgrade_system = 1, .upgrade_multiplier = 1.2 };
    const sensor_pod: ObjectType = .{ .odf = "p3", .kind = .other, .max_health = 100, .ship_upgrade = true, .upgrade_level = 2, .upgrade_system = 4, .upgrade_multiplier = 2 };
    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&ship, 2, .{ 900, 0, 0 }, 0, "b"));
    w.step();
    try testing.expectEqual(@as(f32, 400), w.maxShields(w.get(a).?));
    const p1 = try w.spawn(makeEntity(&shield_pod, 1, .{ 0, 0, 300 }, 0, "p1"));
    _ = try w.spawn(makeEntity(&engine_pod, 1, .{ 0, 0, 300 }, 0, "p2"));
    _ = try w.spawn(makeEntity(&sensor_pod, 1, .{ 0, 0, 300 }, 0, "p3"));
    w.step();
    try testing.expectEqual(@as(f32, 600), w.maxShields(w.get(a).?));
    try testing.expectApproxEqAbs(@as(f32, 120), w.impulseOf(w.get(a).?), 0.01);
    try testing.expectEqual(@as(f32, 1000), w.scanRange(w.get(a).?));
    // Other teams are not upgraded.
    try testing.expectEqual(@as(f32, 400), w.maxShields(w.get(b).?));
    // Losing the pod loses the upgrade; shields over the old maximum drop.
    w.get(a).?.shields = 600;
    w.get(p1).?.alive = false;
    w.step();
    try testing.expectEqual(@as(f32, 400), w.maxShields(w.get(a).?));
    try testing.expect(w.get(a).?.shields <= 400);
}

test "attacking in formation: the leader closes in, the others keep their slots around it" {
    const weapons = [_]types.Weapon{.{ .odf = "gun", .range = 300, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 1, .speed = 1e6 } }};
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 500, .radius = 20, .weapons = &weapons, .movement = .{ .max_speed = 100, .accel = 5, .turn_rate = 4 } };
    const base: ObjectType = .{ .odf = "base", .kind = .starbase, .max_health = 1e6, .radius = 50 };
    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    const t = try w.spawn(makeEntity(&base, 2, .{ 0, 0, 2000 }, 0, "t"));
    const lead = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "lead"));
    const wing = try w.spawn(makeEntity(&ship, 1, .{ 100, 0, 0 }, 0, "wing"));
    const ids = [_]u32{ lead, wing };
    const offsets = [_][3]f32{ .{ 0, 0, 0 }, .{ 100, 0, 0 } };
    w.orderFormationAttack(&ids, &offsets, t);
    try testing.expect(w.get(wing).?.group != 0);
    for (0..300) |_| w.step();
    const l = w.get(lead).?;
    const g = w.get(wing).?;
    // The leader went in; the wing kept its slot beside it.
    try testing.expect(l.position[2] > 1300);
    try testing.expectEqual(t, g.attack.?);
    try testing.expect(World.distance(g.position, l.position) < 160);
}

test "a ship pitches towards the height it moves to, and levels out" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .radius = 20, .movement = .{ .max_speed = 100, .accel = 5, .turn_rate = 2 } };
    var w = World.init(testing.allocator, 2);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    w.order(a, .{ 0, 300, 1000 });
    var most: f32 = 0;
    for (0..40) |_| {
        w.step();
        most = @max(most, w.get(a).?.pitch);
    }
    try testing.expect(most > 0.1);
    for (0..400) |_| w.step();
    try testing.expectApproxEqAbs(@as(f32, 0), w.get(a).?.pitch, 0.01);
}

test "planets lose population to hits but are never destroyed; only some ships may attack them" {
    const weapons = [_]types.Weapon{.{ .odf = "gun", .range = 500, .shot_delay = 1, .hit_chance = 1, .ordnance = .{ .damage = 100, .speed = 1e6 } }};
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .range_scan = 800, .weapons = &weapons, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const bomber: ObjectType = .{ .odf = "bomber", .kind = .ship, .max_health = 100, .range_scan = 800, .weapons = &weapons, .can_attack_planets = true, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 3 } };
    const planet: ObjectType = .{ .odf = "p", .kind = .planet, .max_health = 1000, .radius = 100 };
    var w = World.init(testing.allocator, 3);
    defer w.deinit();
    const p = try w.spawn(makeEntity(&planet, 0, .{ 0, 0, 300 }, 0, "p"));
    w.get(p).?.colonized_by = 2;
    w.get(p).?.crew = 50;
    w.get(p).?.population = 400;
    const a = try w.spawn(makeEntity(&ship, 1, .{ 0, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&bomber, 1, .{ 50, 0, 0 }, 0, "b"));
    w.orderAttack(a, p);
    try testing.expect(w.get(a).?.attack == null);
    w.orderAttack(b, p);
    try testing.expectEqual(p, w.get(b).?.attack.?);
    for (0..200) |_| w.step();
    const pe = w.get(p).?;
    try testing.expect(pe.alive);
    try testing.expect(pe.population < 400);
}

test "five ships built to a rally point all stay there" {
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 100, .build_time = 3, .radius = 20, .movement = .{ .max_speed = 100, .accel = 1, .turn_rate = 2 } };
    var db = odf.Database.init(testing.allocator);
    defer db.deinit();
    var table = types.Table.init(testing.allocator, &db);
    defer table.deinit();
    try table.map.put(table.arena.allocator(), "ship", @constCast(&ship));
    const yard_items = [_][]const u8{"ship"};
    const yard: ObjectType = .{ .odf = "yard", .kind = .shipyard, .max_health = 1000, .radius = 100, .build_items = &yard_items };
    var w = World.init(testing.allocator, 5);
    defer w.deinit();
    const y = try w.spawn(makeEntity(&yard, 1, .{ 0, 0, 0 }, 0, "y"));
    w.get(y).?.rally = .{ 600, 0, 600 };
    for (0..5) |_| try w.queueBuild(&table, y, "ship");
    // The later ones arrive in a crowd round the first; none goes back.
    for (0..600) |_| w.step();
    try testing.expectEqual(@as(usize, 6), w.entities.items.len);
    for (w.entities.items[1..]) |*e| {
        try testing.expect(World.distance(e.position, .{ 600, 0, 600 }) < 150);
        try testing.expect(e.goal == null);
    }
}

test "a gun that outranges its ship's sensors needs a spotter; sensors out sees damagedScan" {
    const gun = [_]types.Weapon{.{ .odf = "g", .range = 1200, .shot_delay = 1, .ordnance = .{ .damage = 1, .speed = 1e6 } }};
    const art: ObjectType = .{ .odf = "art", .kind = .ship, .max_health = 100, .radius = 10, .range_scan = 900, .damaged_scan = 125, .weapons = &gun };
    const plain: ObjectType = .{ .odf = "p", .kind = .ship, .max_health = 1000, .radius = 10, .range_scan = 100 };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    const a = try w.spawn(makeEntity(&art, 1, .{ 0, 0, 0 }, 0, "a"));
    const t = try w.spawn(makeEntity(&plain, 2, .{ 1100, 0, 0 }, 0, "t"));
    for (0..30) |_| w.step();
    try testing.expect(w.get(a).?.attack == null);
    // Ordered: it keeps the target but holds fire until it is seen.
    w.orderAttack(a, t);
    for (0..30) |_| w.step();
    try testing.expectEqual(t, w.get(a).?.attack.?);
    try testing.expectEqual(@as(f32, 1000), w.get(t).?.health);
    // A spotter next to the target.
    const s = try w.spawn(makeEntity(&plain, 1, .{ 1100, 0, 50 }, 0, "s"));
    for (0..30) |_| w.step();
    try testing.expect(w.get(t).?.health < 1000);
    w.get(s).?.alive = false;
    // Sensors out.
    try testing.expectEqual(@as(f32, 900), w.scanRange(w.get(a).?));
    w.get(a).?.offline |= @as(u8, 1) << @intCast(@backingInt(types.Subsystem.sensors));
    try testing.expectEqual(@as(f32, 125), w.scanRange(w.get(a).?));
}

test "nebulae: overlapping clouds count once, stations too; crew loss without life support" {
    const metreon: ObjectType = .{ .odf = "m", .kind = .nebula, .effect_radius = 300, .nebula = .{ .nebula_type = 2, .damage = 25 } };
    const radioactive: ObjectType = .{ .odf = "r", .kind = .nebula, .effect_radius = 300, .nebula = .{ .nebula_type = 1, .disable_crew = true } };
    const ship: ObjectType = .{ .odf = "ship", .kind = .ship, .max_health = 1000, .radius = 20, .costs = .{ .crew = 200 }, .life_support_loss = 2, .movement = .{ .max_speed = 100 } };
    const base: ObjectType = .{ .odf = "base", .kind = .station, .max_health = 1000, .radius = 20 };
    var w = World.init(testing.allocator, 1);
    defer w.deinit();
    for (0..5) |_| _ = try w.spawn(makeEntity(&metreon, 0, .{ 0, 0, 0 }, 0, "n"));
    for (0..5) |_| _ = try w.spawn(makeEntity(&radioactive, 0, .{ 3000, 0, 0 }, 0, "n"));
    const a = try w.spawn(makeEntity(&ship, 1, .{ 100, 0, 0 }, 0, "a"));
    const b = try w.spawn(makeEntity(&base, 1, .{ -100, 0, 0 }, 0, "b"));
    const c = try w.spawn(makeEntity(&ship, 1, .{ 3000, 0, 0 }, 0, "c"));
    try w.buildNav();
    w.get(c).?.crew = 100;
    const before = [2]f32{ w.get(a).?.health + w.get(a).?.shields, w.get(b).?.health + w.get(b).?.shields };
    for (0..2 * tick_rate) |_| w.step();
    // 25 a second, not 125 (some goes to systems and crew instead).
    for ([_]u32{ a, b }, before) |id, was| {
        const lost = was - w.get(id).?.health - w.get(id).?.shields;
        try testing.expect(lost > 38 and lost < 51);
    }
    // 2% of the crew aboard plus one: about 3 a second from 100.
    try testing.expectApproxEqAbs(@as(f32, 94.1), w.get(c).?.crew, 0.2);
}
