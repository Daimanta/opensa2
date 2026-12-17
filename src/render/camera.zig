//! Orbit camera for viewers: drag to rotate, scroll to zoom, right-drag
//! (or shift-drag) to pan.

const std = @import("std");
const math = @import("armada").math;

pub const OrbitCamera = struct {
    target: math.Vec3 = .{ 0, 0, 0 },
    distance: f32 = 100,
    /// Radians around +Y, 0 = looking along -Z.
    yaw: f32 = 0.6,
    /// Radians above the horizon.
    pitch: f32 = 0.35,
    min_distance: f32 = 1,
    max_distance: f32 = 100_000,

    pub fn eye(self: *const OrbitCamera) math.Vec3 {
        const cp = @cos(self.pitch);
        return math.add(self.target, .{
            self.distance * cp * @sin(self.yaw),
            self.distance * @sin(self.pitch),
            self.distance * cp * @cos(self.yaw),
        });
    }

    pub fn view(self: *const OrbitCamera) math.Mat4 {
        return math.lookAt(self.eye(), self.target, .{ 0, 1, 0 });
    }

    pub fn rotate(self: *OrbitCamera, dx: f32, dy: f32) void {
        self.yaw -= dx * 0.008;
        self.pitch = std.math.clamp(self.pitch + dy * 0.008, -1.55, 1.55);
    }

    pub fn zoom(self: *OrbitCamera, scroll: f32) void {
        self.distance = std.math.clamp(self.distance * std.math.pow(f32, 0.9, scroll), self.min_distance, self.max_distance);
    }

    /// Moves the target in the camera's screen plane.
    pub fn pan(self: *OrbitCamera, dx: f32, dy: f32) void {
        const forward = math.normalize(math.sub(self.target, self.eye()));
        const right = math.normalize(math.cross(forward, .{ 0, 1, 0 }));
        const up = math.cross(right, forward);
        const s = self.distance * 0.0015;
        self.target = math.add(self.target, math.add(math.scale(right, -dx * s), math.scale(up, dy * s)));
    }

    /// Frames a sphere of `radius` around `center`.
    pub fn frame(self: *OrbitCamera, center: math.Vec3, radius: f32) void {
        self.target = center;
        self.distance = @max(radius * 2.6, self.min_distance);
    }
};
