# Images and palettes

Decoders: `src/formats/tga.zig`, `bmp.zig`, `palette.zig`. All decode to RGBA8,
top row first.

- TGA (2,115 files): all uncompressed true colour: 24-bit (1,002), 32-bit with
  8 alpha bits (1,086), 32-bit declaring 0 alpha bits (27; alpha forced to 255),
  bottom-up and top-down. RLE, colour-mapped and greyscale are supported for
  mods. `metal.tga` has stale colour-map fields with no colour map.
- BMP (603): uncompressed 24-bit (591) and 32-bit (12). The map thumbnails in
  `bzn/` have junk in the header's reserved bytes.
- PAL / ACT: 768 bytes of RGB (`.act` may add a 4-byte trailer).

Verified pixel-for-pixel against Pillow on a sample covering every variant.
