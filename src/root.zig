//! opensa2: an open-source reimplementation of Star Trek: Armada II.
//!
//! This module is the engine library. It ships no game content; everything
//! is read from an Armada II install that the player owns.

pub const install = @import("install.zig");
pub const files = @import("files.zig");
pub const math = @import("math.zig");
pub const sniff = @import("formats/sniff.zig");
pub const odf = @import("formats/odf.zig");
pub const cfg = @import("formats/cfg.zig");
pub const image = @import("formats/image.zig");
pub const tga = @import("formats/tga.zig");
pub const bmp = @import("formats/bmp.zig");
pub const palette = @import("formats/palette.zig");
pub const sod = @import("formats/sod.zig");
pub const bzn = @import("formats/bzn.zig");
pub const tt = @import("formats/tt.zig");
pub const spr = @import("formats/spr.zig");
pub const blocks = @import("formats/blocks.zig");
pub const pe = @import("formats/pe.zig");
pub const bink = @import("formats/bink.zig");
pub const bink_tables = @import("formats/bink_tables.zig");
pub const bink_video = @import("formats/bink_video.zig");
pub const bink_audio = @import("formats/bink_audio.zig");
pub const textseq = @import("formats/textseq.zig");
pub const labelmap = @import("formats/labelmap.zig");
pub const inputmap = @import("formats/inputmap.zig");
pub const settings = @import("shell/settings.zig");
pub const campaign = @import("shell/campaign.zig");
pub const userdata = @import("shell/userdata.zig");
pub const dialog = @import("shell/dialog.zig");
pub const serial = @import("shell/serial.zig");
pub const jsonsave = @import("shell/jsonsave.zig");
pub const savefile = @import("shell/savefile.zig");
pub const script = @import("script/root.zig");
pub const textures = @import("assets/textures.zig");
pub const model = @import("assets/model.zig");
pub const sprites = @import("assets/sprites.zig");
pub const animation = @import("assets/animation.zig");
pub const teamcolors = @import("assets/teamcolors.zig");
pub const sim = @import("sim/world.zig");
pub const msvc_map = @import("re/msvc_map.zig");
pub const demangle = @import("re/demangle.zig");

test {
    _ = install;
    _ = math;
    _ = sniff;
    _ = odf;
    _ = cfg;
    _ = tga;
    _ = bmp;
    _ = palette;
    _ = sod;
    _ = bink;
    _ = bink_tables;
    _ = bink_video;
    _ = bink_audio;
    _ = textseq;
    _ = labelmap;
    _ = inputmap;
    _ = settings;
    _ = campaign;
    _ = userdata;
    _ = serial;
    _ = savefile;
    _ = bzn;
    _ = tt;
    _ = spr;
    _ = blocks;
    _ = textures;
    _ = model;
    _ = sprites;
    _ = animation;
    _ = teamcolors;
    _ = sim;
    _ = pe;
    _ = script;
    _ = msvc_map;
    _ = demangle;
}
