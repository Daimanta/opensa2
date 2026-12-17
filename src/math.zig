//! Minimal 3D math for the renderer. Matrices are column-major `[16]f32`
//! (OpenGL layout), multiplied as `projection * view * model * vertex`.
//! World space is right-handed, +Y up.

const std = @import("std");

pub const Vec3 = [3]f32;
pub const Mat4 = [16]f32;

pub const identity: Mat4 = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };

pub fn mul(a: Mat4, b: Mat4) Mat4 {
    var r: Mat4 = undefined;
    for (0..4) |col| {
        for (0..4) |row| {
            var sum: f32 = 0;
            for (0..4) |k| sum += a[k * 4 + row] * b[col * 4 + k];
            r[col * 4 + row] = sum;
        }
    }
    return r;
}

/// The view matrix without its translation: for skies and starfields drawn
/// as if infinitely far away.
pub fn rotationOnly(view: Mat4) Mat4 {
    var m = view;
    m[12] = 0;
    m[13] = 0;
    m[14] = 0;
    return m;
}

pub fn translation(t: Vec3) Mat4 {
    var m = identity;
    m[12] = t[0];
    m[13] = t[1];
    m[14] = t[2];
    return m;
}

pub fn scaling(s: f32) Mat4 {
    var m = identity;
    m[0] = s;
    m[5] = s;
    m[10] = s;
    return m;
}

pub fn rotationX(angle: f32) Mat4 {
    const c = @cos(angle);
    const s = @sin(angle);
    return .{ 1, 0, 0, 0, 0, c, s, 0, 0, -s, c, 0, 0, 0, 0, 1 };
}

pub fn rotationZ(angle: f32) Mat4 {
    const c = @cos(angle);
    const s = @sin(angle);
    return .{ c, s, 0, 0, -s, c, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
}

pub fn rotationY(angle: f32) Mat4 {
    const c = @cos(angle);
    const s = @sin(angle);
    return .{ c, 0, -s, 0, 0, 1, 0, 0, s, 0, c, 0, 0, 0, 0, 1 };
}

/// Perspective projection. `zero_to_one` selects the D3D/Metal clip-space
/// depth range [0,1]; otherwise OpenGL's [-1,1].
pub fn perspective(fovy: f32, aspect: f32, near: f32, far: f32, zero_to_one: bool) Mat4 {
    const f = 1.0 / @tan(fovy / 2);
    var m: Mat4 = @splat(0);
    m[0] = f / aspect;
    m[5] = f;
    m[11] = -1;
    if (zero_to_one) {
        m[10] = far / (near - far);
        m[14] = near * far / (near - far);
    } else {
        m[10] = (far + near) / (near - far);
        m[14] = 2 * far * near / (near - far);
    }
    return m;
}

pub fn lookAt(eye: Vec3, target: Vec3, up: Vec3) Mat4 {
    const f = normalize(sub(target, eye));
    const s = normalize(cross(f, up));
    const u = cross(s, f);
    return .{
        s[0],         u[0],         -f[0],       0,
        s[1],         u[1],         -f[1],       0,
        s[2],         u[2],         -f[2],       0,
        -dot(s, eye), -dot(u, eye), dot(f, eye), 1,
    };
}

/// A Storm3D 3x4 object transform (left-handed, row vectors) as a 4x4 in
/// our right-handed world: S * T * S with S = mirror Z. Use it for models
/// built by `assets/model.zig`, whose vertices are already mirrored.
pub fn fromStorm3D(t: [12]f32) Mat4 {
    // Column-major: column j holds the image of basis vector j.
    return .{
        t[0],  t[1],  -t[2],  0,
        t[3],  t[4],  -t[5],  0,
        -t[6], -t[7], t[8],   0,
        t[9],  t[10], -t[11], 1,
    };
}

pub fn transformPoint(m: Mat4, p: Vec3) Vec3 {
    return .{
        m[0] * p[0] + m[4] * p[1] + m[8] * p[2] + m[12],
        m[1] * p[0] + m[5] * p[1] + m[9] * p[2] + m[13],
        m[2] * p[0] + m[6] * p[1] + m[10] * p[2] + m[14],
    };
}

pub fn add(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

pub fn sub(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

pub fn scale(a: Vec3, s: f32) Vec3 {
    return .{ a[0] * s, a[1] * s, a[2] * s };
}

pub fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

pub fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

pub fn normalize(v: Vec3) Vec3 {
    const len = @sqrt(dot(v, v));
    if (len < 1e-12) return .{ 0, 0, 0 };
    return scale(v, 1 / len);
}

const testing = std.testing;

fn expectVec(expected: Vec3, actual: Vec3) !void {
    for (0..3) |i| try testing.expectApproxEqAbs(expected[i], actual[i], 1e-5);
}

test "mul, translation, rotation" {
    const m = mul(translation(.{ 1, 2, 3 }), rotationY(std.math.pi / 2.0));
    // Rotate +X by 90 degrees about Y -> -Z, then translate.
    try expectVec(.{ 1, 2, 2 }, transformPoint(m, .{ 1, 0, 0 }));
}

test "lookAt puts the target on the -Z axis" {
    const v = lookAt(.{ 0, 0, 10 }, .{ 0, 0, 0 }, .{ 0, 1, 0 });
    try expectVec(.{ 0, 0, -10 }, transformPoint(v, .{ 0, 0, 0 }));
}

test "perspective depth ranges" {
    const near: f32 = 1;
    const far: f32 = 100;
    for ([_]bool{ true, false }) |zo| {
        const p = perspective(1, 1, near, far, zo);
        // Clip z/w at the near and far planes.
        const zn = (p[10] * -near + p[14]) / near;
        const zf = (p[10] * -far + p[14]) / far;
        try testing.expectApproxEqAbs(@as(f32, if (zo) 0 else -1), zn, 1e-5);
        try testing.expectApproxEqAbs(@as(f32, 1), zf, 1e-5);
    }
}

test "fromStorm3D matches mirroring around the SOD transform" {
    const sod = @import("formats/sod.zig");
    // Rotation about Y plus a translation, in Storm3D space.
    const t: [12]f32 = .{ 0, 0, -1, 0, 1, 0, 1, 0, 0, 5, 6, 7 };
    const p_sod: Vec3 = .{ 1, 2, 3 };
    const expected_sod = sod.transformPoint(t, p_sod);
    const expected: Vec3 = .{ expected_sod[0], expected_sod[1], -expected_sod[2] };
    try expectVec(expected, transformPoint(fromStorm3D(t), .{ p_sod[0], p_sod[1], -p_sod[2] }));
}
