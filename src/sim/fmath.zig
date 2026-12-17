//! Deterministic maths for the simulation.
//!
//! `@sin` and `@cos` become calls into the platform's maths library, whose
//! results differ in the last bits between Windows, Linux and macOS; one
//! differing bit is enough for lockstep multiplayer and replays to drift
//! apart. These versions only use +, -, *, / and rounding, which IEEE 754
//! defines exactly, so every platform computes the same bits. (Zig does
//! not fuse multiply-adds unless asked, and `std.math.atan2` is plain Zig
//! code built from the same operations.)

const std = @import("std");

const half_pi_hi: f64 = 1.57079632673412561417e+00;
const half_pi_lo: f64 = 6.07710050650619224932e-11;
const two_over_pi: f64 = 6.36619772367581382433e-01;

/// sin(x) and cos(x) for |x| up to about 1e6.
pub fn sinCos(x: f32) struct { sin: f32, cos: f32 } {
    const xd: f64 = x;
    const k = @round(xd * two_over_pi);
    // r = x - k * pi/2 in two steps to keep precision.
    const r = (xd - k * half_pi_hi) - k * half_pi_lo;
    const r2 = r * r;
    // Taylor series on |r| <= pi/4: error below 1e-11.
    const s = r * (1.0 + r2 * (-1.0 / 6.0 + r2 * (1.0 / 120.0 + r2 * (-1.0 / 5040.0 + r2 * (1.0 / 362880.0 + r2 * (-1.0 / 39916800.0 + r2 * (1.0 / 6227020800.0)))))));
    const c = 1.0 + r2 * (-0.5 + r2 * (1.0 / 24.0 + r2 * (-1.0 / 720.0 + r2 * (1.0 / 40320.0 + r2 * (-1.0 / 3628800.0 + r2 * (1.0 / 479001600.0))))));
    const q: i64 = @intFromFloat(k);
    return switch (@mod(q, 4)) {
        0 => .{ .sin = @floatCast(s), .cos = @floatCast(c) },
        1 => .{ .sin = @floatCast(c), .cos = @floatCast(-s) },
        2 => .{ .sin = @floatCast(-s), .cos = @floatCast(-c) },
        else => .{ .sin = @floatCast(-c), .cos = @floatCast(s) },
    };
}

pub fn sin(x: f32) f32 {
    return sinCos(x).sin;
}

pub fn cos(x: f32) f32 {
    return sinCos(x).cos;
}

pub fn atan2(y: f32, x: f32) f32 {
    return std.math.atan2(y, x);
}

test "sin and cos match the library closely" {
    var x: f32 = -50;
    while (x < 50) : (x += 0.0137) {
        try std.testing.expectApproxEqAbs(@sin(x), sin(x), 2e-6);
        try std.testing.expectApproxEqAbs(@cos(x), cos(x), 2e-6);
    }
    try std.testing.expectEqual(@as(f32, 0), sin(0));
    try std.testing.expectEqual(@as(f32, 1), cos(0));
}
