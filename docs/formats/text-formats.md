# Other text formats

## TT: tech trees (`techtree/*.tt`, 38 files) — `src/formats/tt.zig`

`#include base.tt`, then `name.odf N dep1.odf ... depN.odf`. `N = 0`: always
buildable; `-1`: impossible, blocks dependants; `-2`: impossible, dependants
unaffected. Later lines override earlier ones (missions include `tech1.tt`
and then disable units).

## SPR: sprite tables (`Sprites/*.spr`, 32 files) — `src/formats/spr.zig`

Starts with `sprite_table`. Statements: `@include`, `@key=value` settings that
apply to following sprites (`@reference`, `@tmaterial`, `@skip`, ...), sprite
rectangles `name texture u v w h [@options]`, `@sprite_node name sprite anim
(w,h) (r,g,b) [billboard]`, `@animation` blocks (spec line `field keys length
interpolation`, optional `@auto=...`, `@keyframes`, numeric keyframe lines)
and `@emitter ... @end_emitter` blocks of `key=value`. Comments: `#`, `//`.
Unbalanced brackets in the data are tolerated.

## Brace blocks (`Input.map`, `label.map`, `events.dat`) — `src/formats/blocks.zig`

`name {` ... `}` blocks of tokenised lines: words, `"quoted"`, `<tag>`,
`{free text}`. `+ key value` lines are looked up with `Block.entry`.
`events.dat` has six sound names with a missing closing quote; they run to
end of line.

## GUI layout (`misc/gui_*.cfg`, 8 files)

ODF syntax (`key = values`, `#include`), parsed with the ODF parser.

## Not parsed

`gamespy.cfg` (dead GameSpy servers), help HTML, readmes, `.url`.
