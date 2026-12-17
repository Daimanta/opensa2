//! What every shell screen offers (credits, options, single player,
//! Admiral's Log, technology tree, save/load, instant action setup), so
//! the game can keep a stack of them and pass input to the one on top
//! (src/app/stack.zig). Each screen type has:
//!
//!   draw(self, u, Frame)           one frame
//!   mouseMove(self, x, y)          the pointer, on the 800x600 screen
//!   mouseDown(self, x, y)          left button down
//!   mouseUp(self, x, y) Result     left button up
//!   wheel(self, dx, dy)            the mouse wheel
//!   keyDown(self, Key) Result      a key going down
//!   char(self, codepoint)          typed text
//!
//! where Result is the screen's own; any but draw may be left out.

/// The frame being drawn: seconds since the last, and the window's size.
pub const Frame = struct {
    dt: f64,
    w: f32,
    h: f32,
};

/// The keys the screens use.
pub const Key = struct {
    code: Code,
    /// Held down and repeating.
    repeat: bool = false,

    pub const Code = enum { escape, enter, space, pause, backspace, up, down, left, right, page_up, page_down, other };
};

/// -1, 0 or 1: up, none, down (wheel `dy` > 0 is up).
pub fn rows(d: f32) i32 {
    return if (d > 0) -1 else if (d < 0) 1 else 0;
}
