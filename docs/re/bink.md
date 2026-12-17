# Bink video (BIKi) — notes for our decoder

How the game's binkw32.dll (1.x, Nov 2001) decodes video, learned from
its non-MMX code paths and checked with `src/tools/bikref` (the DLL run in our
x86 interpreter). Our decoder (src/formats/bink*.zig) is written from these
notes; its fixed tables are read from the user's binkw32.dll at run time.
Addresses are the DLL's own (preferred base 0x30000000).

## Running the DLL (bikref)

- BinkOpen(name, 0x08000000): no threaded I/O (else it creates an I/O
  thread object, 0x30004e12).
- The CPU check (0x30016be0) toggles EFLAGS.ID and tests CPUID bit 23
  (MMX); our interpreter keeps ID fixed, so the DLL takes plain x86 paths.
- BinkDoFrame → 0x30009700 (frame) → 0x30009870 (plane) ×3.
- A frame of singleplayer.bik (320x168) costs about 3 million guest
  instructions.

## Frame (0x30009700)

- Planes: alpha (if flags & 0x100000), luma, then two chroma planes of
  ((w + 1) / 2, (h + 1) / 2). Plane sizes are rounded up to multiples of
  8. Grayscale (0x20000): no chroma.
- Revision 'i': a u32 byte size precedes the alpha plane and the luma
  plane (the caller's flag 0x8000 marks files without it).

## Plane (0x30009870)

Bit reader: little-endian 32-bit words, least significant bit first.

Nine bundles (0x3000b070 sets them up). A bundle's element count per row
is read with `bitlength(blocks_per_row × per_block + 511)` bits, where
blocks_per_row = plane_width / 8 (sub-block types: width / 16):

| bundle | element bits | per block | signed |
|---|---|---|---|
| block types | 4 | 1 | no |
| sub-block types | 4 | 1 (width / 2) | no |
| colours | 8 | 64 | no |
| patterns | 8 | 8 | no |
| x offsets | 5 | 1 | yes |
| y offsets | 5 | 1 | yes |
| intra DC | 11 | 1 | no |
| inter DC | 11 | 1 | yes |
| runs | 4 | 48 | no |

Huffman trees are read once per plane (0x3000b120), in this order: block
types, sub-block types, 16 colour high-nibble trees, colour (low nibble),
patterns, x offsets, y offsets, runs. A tree decodes by peeking its
maximum code length, looking up a 2^n byte table (high nibble: code
length, low nibble: index) and mapping the index through the tree's
16-symbol permutation.

Each block row first refills the bundles (in this order): block types,
sub-block types (0x3000b640), colours (0x3000bb80; 0x3000b8a0 for older
files), patterns (inline: per byte two codes, low nibble first), x and y
offsets (0x3000be20), intra and inter DC (0x3000c090), runs (inline: a
flag bit; 0 = one code per element, 1 = one 4-bit value repeated).

Block types (jump table 0x3000b028): 0 skip 0x30009fb6, 1 scaled
0x3000aa39, 2 motion 0x3000a8c4, 3 run 0x3000a053, 4 residue 0x3000a2c2,
5 intra 0x3000a226, 6 fill 0x3000a590, 7 inter 0x3000a413, 8 pattern
0x3000a606, 9 raw 0x3000a994. Scaled blocks dispatch on their sub-type
through 0x3000b050.

## Huffman trees (0x3000b120)

The 16 trees are static in the DLL: `0x30061bc0` holds 16 pointers to
decode tables in .rdata (0x30046b78…), `0x30046f50` their maximum code
lengths (4, 5, 5, 5, 5, 5, 5, 6, 6, 6, 6, 6, 6, 7, 7, 7). A decode table
has 2^maxlen bytes: peek maxlen bits (LSB first), look up the byte; high
nibble = bits used, low nibble = index into the symbol map. Our decoder
reads both from the user's DLL.

Per bundle: 4 bits tree number. Tree 0: identity map, nothing more.
Otherwise 1 bit:
- 1: explicit list: 3 bits n, then n + 1 symbols of 4 bits; the unused
  symbols follow in increasing order.
- 0: 2 bits depth. Eight pairs (0,1)…(14,15), one bit each: 1 swaps the
  pair. Depth 0 ends there. Each further level merges neighbouring groups
  (2+2 → 4 for depth ≥ 1, then 4+4 → 8 for depth ≥ 2, 8+8 → 16 for depth
  3). Merge (0x3000b580): while both groups have symbols, a bit picks the
  next one: 1 = second group, 0 = first; then the rest of the other.

## Bundle readers (per block row; nothing is read while the previous
## row's data for that bundle is still unused)

- Block types / sub-block types (0x3000b640): count (len bits); if 0,
  nothing. 1 bit: 1 = one 4-bit value repeated count times; 0 = codes,
  where codes ≥ 12 repeat the previous value 4, 8, 12 or 32 times (table
  at 0x30046f60) and count against the total.
- Colours (0x3000bb80, revision 'i'): count; 1 bit repeat flag (1: one
  colour, repeated count times). A colour = high nibble from tree
  [previous high nibble] (16 trees; previous starts at 0 each plane and
  carries across rows) then low nibble from the bundle's tree; byte =
  high << 4 | low.
- Patterns (inline): count; per byte two codes, low nibble first.
- Motion x/y (0x3000be20): count; 1 bit: 0 = per element a code, and if
  non-zero a sign bit (1 = negative); 1 = one raw 4-bit value with sign
  bit when non-zero, repeated.
- DC (0x3000c090): count; first value: unsigned = 11 bits; signed (inter
  DC) = 10 bits then a sign bit when non-zero. The rest in groups of up
  to 8: 4 bits width; 0 = repeat the previous value for the group, else
  per value width bits delta and a sign bit when non-zero, added to the
  previous value.
- Runs (inline): count; 1 bit: 0 = one code per element, 1 = one raw
  4-bit value repeated.

## Blocks (8x8; `prev` = same place in the previous frame)

Every type except skip sets a per-block byte (map indexed by block
column / 2) to 1; its use is still to be traced.

- 0 skip: copy from prev.
- 2 motion: x = next x offset, y = next y offset (signed bytes); copy the
  8x8 at prev + (x, y).
- 3 run: 4 bits (from the bitstream itself) pick one of 16 scan orders
  (0x30046770, 16 × 64 bytes). Position i from 0: while i < 63: 1 bit
  flag, length = next run + 1; flag 1: one colour for the whole run; flag
  0: a new colour per position. If i ends at exactly 63, position 63
  gets one more colour.
- 6 fill: one colour for all 64 pixels.
- 8 pattern: colours c0, c1, then 8 pattern bytes, one per row; bit k of
  a row (low nibble = pixels 0–3) set = c1, else c0.
- 9 raw: 64 colours, row by row.
- 5 intra DCT: coefficient 0 = next intra DC; coefficients (0x30015aa0);
  4 bits quantiser (from the bitstream); dequantise + IDCT + store
  (0x300152d0 → 0x30014f80; table 0x30047170).
- 7 inter DCT: motion copy into a buffer (x, y offsets); coefficient 0 =
  next inter DC; coefficients (0x30015aa0); 4 bits quantiser;
  dequantise (table 0x30049170) + IDCT, added to the buffer, stored
  (0x30015700).
- 4 residue: motion copy into a buffer; 7 bits mask count; residue
  decode added to the buffer and stored (0x300168d0 → 0x300163d0).

## DCT coefficients (0x30015aa0)

Coefficients are first gathered by "scan position" (0..63), then copied
out in coefficient order. Coefficient 0 (DC) comes from the DC bundle.

- 4 bits: n (bit count of the largest magnitude).
- Work list of entries, byte = position << 2 | mode; new single entries
  go to the front, new groups to the back. Initially: (4,0) (24,0)
  (44,0) (1,3) (2,3) (3,3).
- Passes for planes b = n - 1 down to 1 (mask = 1 << b, value bits = b),
  then a last pass for plane 0 if n ≥ 1. In each pass, for every live
  entry in list order: 1 bit; 0 = leave it; 1 = expand by mode:
  - mode 0: the entry becomes (pos + 4, mode 1); then the four
    coefficients pos..pos+3 are decided.
  - mode 1: the entry becomes (pos, 2); (pos + 4, 2), (pos + 8, 2),
    (pos + 12, 2) are appended.
  - mode 2: the entry is removed; the four coefficients pos..pos+3 are
    decided.
  - mode 3: the coefficient at pos gets its value; the entry is removed.
  Deciding a coefficient: 1 bit; 1 = not yet (a (pos, 3) entry goes to
  the front of the list), 0 = it gets its value now. A value is mask |
  (b bits), then 1 sign bit (1 = negative); in the plane-0 pass it is
  ±1 (sign bit only).
- The output order (scan position → coefficient index) is coded as
  unrolled moves at 0x30016290…; our decoder reads it from those
  instructions.

## Dequantisation and inverse DCT (0x30014f80)

Intra: quantiser table q = 0x30047170 + 256 q (16 tables of 64 i32, in
coefficient order). Inter: 0x30049170 + 256 q (0x30015700). Dequantised
coefficient = (c × Q) >> 11 (arithmetic shift), done as part of the
column pass.

Column pass, per column c (X[r] = coefficient r·8 + c, Q[r] likewise):
- If X[1..7] are all 0: every row = (X0 Q0) >> 11.
- Else, with a_r = (X_r Q_r) >> 11:
  s0 = a0 + a4, d0 = a0 − a4, s2 = a2 + a6, d2 = a2 − a6
  E0 = s0 + s2, E3 = s0 − s2, t = ((d2·2896) >> 11) − s2,
  E1 = d0 + t, E2 = d0 − t
  p = a3 + a5, m = a5 − a3, q = a1 + a7, n = a1 − a7
  O0 = q + p, W = ((n + m)·3784) >> 11
  B1 = ((m·(−5352)) >> 11) − O0 + W
  B2 = (((q − p)·2896) >> 11) − B1
  B3 = ((n·2217) >> 11) − W + B2
  rows 0..7 = E0+O0, E1+B1, E2+B2, E3−B3, E3+B3, E2−B2, E1−B1, E0−O0
Row pass: the same butterflies on each row of the column results (no
multiply by Q), then pixel = (value + 127) >> 8, stored as its low 8 bits
(no clamping): pixels 0..7 = E0+O0, E1+B1, E2+B2, E3−B3, E3+B3, E2−B2,
E1−B1, E0−O0.
Inter (0x30015700): the same transform with the inter table; each pixel
= prediction byte + ((value + 127) >> 8), as a wrapping byte add.

## Residue (0x300163d0, added by 0x300168d0)

64 signed bytes, gathered by scan position, then added (wrapping byte
add) to the motion-compensated prediction; the output order is coded as
unrolled moves in 0x300168d0 (our decoder reads it from there).

- 3 bits + 1: n passes; mask = 1 << (n − 1), halved after each pass.
- Work list as for coefficients but starting (4,0) (24,0) (44,0) (0,2);
  a "non-zero" list starts empty; every applied mask is counted and
  decoding stops right after the (mask count + 1)-th, the mask count
  being the 7 bits read before.
- Each pass: first, for each non-zero coefficient: 1 bit; 1 = add mask
  away from zero (value < 0: subtract). Then the work list as for
  coefficients (same four modes). Making a coefficient significant (the
  "0" decision in a group, or a selected mode-3 entry): append it to the
  non-zero list; 1 sign bit; value = ±mask (1 = negative).

## Scaled blocks and row bookkeeping

- Block type 1 on an even block row: sub-type = next sub-block type − 3
  (table 0x3000b050): 3 run, 5 intra, 6 fill, 8 pattern, 9 raw; 4 and 7
  do nothing. The block's data is decoded as for 8x8 and written at
  double size (16x16); the position then moves on by two block columns.
  On an odd block row, type 1 is skipped (the scaled block above already
  covers it): nothing is read.
- The per-block byte map (block column / 2, shared by the planes at 16x16
  luma granularity, advanced on odd luma rows) is a dirty map for
  blitting; decoding does not need it.
- Output orders (scan position → coefficient / pixel) live in code:
  coefficients in the unrolled copy at 0x30016290…0x300163a0 (pops move
  esp), residues in the unrolled adds of 0x300168d0 (buffer at esp −64
  relative to the running esp). Both are full permutations of 0..63
  (coefficient 0 = DC is not part of the copy).

## Checked

- A bundle refill can hold several rows' worth of elements (its count
  goes up to 2^bits − 1); the rest carries over to the following rows.
- The two chroma planes come V (Cr) first, then U (Cb).
- `bikref --compare` (our decoder next to the DLL, plane by plane, read
  from the DLL's own buffers): every plane of every frame identical for
  singleplayer, InstantAction, Multiplayer, MainBk_flare and
  a2_borg01_victory (1818 planes).

## The main menu's videos (MainMenuDlgProc)

- Three AnimButtons (video, x, y, w, h): singleplayer.bik (14, 31,
  320×168), InstantAction.bik (480, 0, 320×200), multiplayer.bik
  (50, 385, 220×210). A timer tick checks the mouse (CheckRollOver):
  over a button its video is drawn and advances (NextBinkFrame); it plays
  once and holds its last frame (checked in the game: RenderMovie resets
  the play counter only when the button's +0x128 flag is set, which the
  menu's buttons do not have). On leaving, the area is repainted from the
  background and the video reopened (ResetBink, back to frame 0).
- MainBk_flare.bik is drawn at (0, 210). A second timer (id 2, 0x2134 =
  8500 ms) sets its play counter to 1 and wraps it to frame 0; it then
  plays once and is no longer drawn. The counter starts at 0, so the
  first flare comes 8.5 s after the menu opens.
- Videos are copied as 24-bit DIBs (BinkCopyToBuffer flags 0x80000001)
  and drawn opaque with SetDIBitsToDevice.

opensa2 does the same with render/movie.zig (our decoder on a streaming
texture).

## Audio (the FFT variant; all of Armada II's videos)

Setup (0x30014120): block = 2048 samples if the rate ≥ 44100, 1024 if
≥ 22050, else 512, times the channel count (channels are interleaved into
one transform). Overlap = block / 16. Scale = 2 / √block. Bands: for the
critical frequencies (0x30062688: 0, 100, …, 15500 Hz) below
(rate × channels + 1) / 2, edge = f × (block / 2) / that, at least 1; the
last edge is block / 2.

Packet (per track: u32 size, then): u32 output bytes, then blocks until
that many bytes are produced; each block starts on the next 32-bit word.
Block (0x30014310), bits LSB first:
- two floats of 29 bits (mantissa: bits 5–27, exponent: bits 0–4 →
  × 2^(e − 23) via 0x300627c8, sign: bit 28): x[0] = R[0], x[1] = R[n/2];
- 8 bits per band: gain = 10^(q × 0.0664);
- coefficients from index 2: 1 bit; 1 = 4 bits r → run of 8 × runs[r]
  (0x300627b8), 0 = run of 8 (capped at the block); 4 bits width; 0 =
  zeros, else per coefficient width bits and a sign bit when non-zero;
- x[2j], x[2j+1] = coefficient × gain of the band of bin j;
- inverse real DFT (the DLL uses Ooura's rdft, isgn −1): a[k] = (R0 +
  R[n/2](−1)^k)/2 + Σ R[j] cos(2πjk/n) + I[j] sin(2πjk/n);
- sample = round(a[k] × scale) (halves to even), clamped to 16 bits.
Output (0x30014230): the first block of a file is used as it is; later
ones cross-fade their first `overlap` samples with the last block's tail:
(prev (ov − i) + cur i) / ov, rounded down (the DLL's unsigned divide, ov a
power of two). Each block yields block − overlap samples.

Checked (bikref --audio): Activision, Paramount, Mad Doc and 300 frames
of the intro, 4.1 million samples: identical except 0.03 % off by one
(float rounding).

## Playback in opensa2

`render/movie.zig` decodes the first audio track whenever a frame is shown
and pushes the samples into a stream in `render/audio.zig`. The stream keeps
a ring of stereo floats and resamples it to the output rate. Video frames
follow the wall clock. Each packet carries about one frame of sound, so
pushing one packet per shown frame keeps picture and sound in step. For the
intro and the three logos, the decoded audio is as long as the video
(`bikref --ours` prints both lengths).

## Menu sounds

- **Music.** While in the shell, do_smain (0x606f36) creates
  `AudioMusic2D("shellsd0.wav", 0x21)`. The file is
  sounds/effects/Shellsd0.WAV (44100 Hz mono). The game keeps it looping
  until the shell exits.
- **ShellButton::SetButtonMode (0x5a4bd0).** When its sound flag is set, it
  plays an AudioSound2D. The file is the button's own sound
  (SetSoundFile, fields 0xf0/0x130) if it has one, else a default:
  - mode 1 (roll-over): cornron.wav;
  - mode 2 (down): cornrclk.wav.
- **Which buttons sound.** The main menu's four panel buttons are
  ShellButtonSelBoxes and have no sound file of their own, so they use these
  defaults. The AnimButtons (the three video buttons) play no sound.
