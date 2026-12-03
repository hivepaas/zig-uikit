//! Kinetic scrolling: a touchpad's two-finger scroll that carries on after
//! the fingers lift, slowing down, as on every desktop.
//!
//! The Mac does this itself -- AppKit sends the momentum as scroll events of
//! their own -- and Wayland does not. A compositor sends the fingers'
//! distances as `wl_pointer.axis` with source `finger`, then `axis_stop` when
//! they lift, and what happens next is the client's: GTK and Qt each have a
//! kinetic scroller, and a toolkit without one stops dead under the fingers.
//!
//! **The velocity comes from the events' own times**, not from when they
//! arrived: a compositor stamps each one, and the stamps are what the fingers
//! did, where arrival is what the scheduler did. The samples from the last
//! `window_ms` before the last one give the velocity at the lift. Fingers
//! that rested before lifting -- more than `max_rest_ms` between the last
//! movement and the stop -- meant to stop, and get no fling.
//!
//! **The fling is a function of time, not a sequence of steps.** The offset
//! after `t` is `v0 * tau * (1 - e^(-t/tau))`: the velocity decays
//! exponentially with time constant `tau`, and it ends when the speed drops
//! below `stop_speed`, which is `tau * ln(|v0| / stop_speed)` after the lift.
//! Each `step` returns the difference between where that function is now and
//! where it was at the previous step, so the distance in total is
//! `tau * (|v0| - stop_speed)` along `v0` however the frames fall. A test can
//! check it exactly, and a dropped frame does not shorten it.
//!
//! The constants are a choice, not a measurement: a 325 ms time constant is
//! the one iOS-like scrollers use (Ariya Hidayat's write-up of kinetic
//! scrolling gives it), and with it a fling of 1000 units a second carries on
//! for about 320 units over a second and a half.

const std = @import("std");
const geometry = @import("geometry.zig");
const Point = geometry.Point;

pub const time_constant_s: f32 = 0.325;
/// Slower than this at the lift, in units a second, and nothing carries on.
pub const start_speed: f32 = 100;
/// A fling ends when its speed falls below this.
pub const stop_speed: f32 = 10;
/// The samples the velocity is taken over, back from the last one.
pub const window_ms: u32 = 100;
/// The longest the fingers may rest between the last movement and lifting,
/// and still fling.
pub const max_rest_ms: u32 = 50;
/// Faster than any hand, and a bound on a velocity two stamps a millisecond
/// apart would otherwise make absurd.
pub const max_speed: f32 = 8000;

const Sample = struct { t: u32, d: Point };

pub const Kinetic = struct {
    samples: [16]Sample = undefined,
    count: usize = 0,
    /// Set from `release` to the fling's end.
    fling: ?Fling = null,

    const Fling = struct {
        /// Units a second at the lift.
        v: Point,
        start_ns: u64,
        /// How long it runs, from `start_ns`.
        duration_s: f32,
        /// How far along the curve the last `step` got, in seconds.
        done_s: f32 = 0,
    };

    /// A distance the fingers moved, stamped `t_ms` by the compositor. Two
    /// axes stamped alike are one movement. A movement while a fling runs
    /// is the fingers back on the pad, which stops it.
    pub fn sample(self: *Kinetic, t_ms: u32, d: Point) void {
        self.fling = null;
        if (self.count > 0 and self.samples[self.count - 1].t == t_ms) {
            self.samples[self.count - 1].d.x += d.x;
            self.samples[self.count - 1].d.y += d.y;
            return;
        }
        if (self.count == self.samples.len) {
            std.mem.copyForwards(Sample, self.samples[0 .. self.count - 1], self.samples[1..self.count]);
            self.count -= 1;
        }
        self.samples[self.count] = .{ .t = t_ms, .d = d };
        self.count += 1;
    }

    /// The fingers lifted at `t_ms` on the compositor's clock, which this
    /// process saw at `now_ns` on its own. Returns whether a fling began.
    pub fn release(self: *Kinetic, t_ms: u32, now_ns: u64) bool {
        defer self.count = 0;
        if (self.fling != null) return true;
        const v = self.velocityAt(t_ms) orelse return false;
        const speed = @sqrt(v.x * v.x + v.y * v.y);
        if (speed < start_speed) return false;
        self.fling = .{
            .v = v,
            .start_ns = now_ns,
            .duration_s = time_constant_s * @log(speed / stop_speed),
        };
        return true;
    }

    /// The velocity at the lift, in units a second, or null when there is
    /// none to speak of: too few samples, or fingers that rested first.
    fn velocityAt(self: *const Kinetic, t_ms: u32) ?Point {
        if (self.count < 2) return null;
        const last = self.samples[self.count - 1];
        if (t_ms -% last.t > max_rest_ms and t_ms -% last.t < 1 << 31) return null;
        // Back from the last sample while within the window. The first
        // sample in it marks the start of the interval; its own distance was
        // covered before then and is not counted.
        var first = self.count - 1;
        while (first > 0 and last.t -% self.samples[first - 1].t <= window_ms) first -= 1;
        if (first == self.count - 1) return null;
        const span_ms = last.t -% self.samples[first].t;
        if (span_ms == 0) return null;
        var sum: Point = .{ .x = 0, .y = 0 };
        for (self.samples[first + 1 .. self.count]) |s| {
            sum.x += s.d.x;
            sum.y += s.d.y;
        }
        const span_s = @as(f32, @floatFromInt(span_ms)) / 1000;
        var v: Point = .{ .x = sum.x / span_s, .y = sum.y / span_s };
        const speed = @sqrt(v.x * v.x + v.y * v.y);
        if (speed > max_speed) {
            v.x *= max_speed / speed;
            v.y *= max_speed / speed;
        }
        return v;
    }

    /// Stops a fling: a wheel, a click, or the box it was scrolling at its
    /// end. The samples go too.
    pub fn cancel(self: *Kinetic) void {
        self.fling = null;
        self.count = 0;
    }

    pub fn active(self: *const Kinetic) bool {
        return self.fling != null;
    }

    /// How far the fling went since the last step, at `now_ns` on this
    /// process's clock. Zero when there is none, and the remainder of the
    /// curve on the step that passes its end, after which there is none.
    pub fn step(self: *Kinetic, now_ns: u64) Point {
        const f = &(self.fling orelse return .{ .x = 0, .y = 0 });
        const elapsed: f32 = @as(f32, @floatFromInt(now_ns -| f.start_ns)) / std.time.ns_per_s;
        const t = @min(elapsed, f.duration_s);
        const a = travelled(f.done_s);
        const b = travelled(t);
        f.done_s = t;
        const d: Point = .{ .x = f.v.x * (b - a), .y = f.v.y * (b - a) };
        if (t >= f.duration_s) self.fling = null;
        return d;
    }

    /// The fling's whole distance from the lift: `v0 * tau * (1 - e^(-T/tau))`
    /// at its end `T`, which is `tau * (|v0| - stop_speed)` along `v0`.
    pub fn distance(v: Point) Point {
        const speed = @sqrt(v.x * v.x + v.y * v.y);
        if (speed < start_speed) return .{ .x = 0, .y = 0 };
        const k = time_constant_s * (1 - stop_speed / speed);
        return .{ .x = v.x * k, .y = v.y * k };
    }
};

/// Seconds of distance per unit of initial velocity, `t` seconds in.
fn travelled(t: f32) f32 {
    return time_constant_s * (1 - @exp(-t / time_constant_s));
}

const testing = std.testing;
const ms = std.time.ns_per_ms;

/// Five movements of 10 units, 10 ms apart, lifted 5 ms after the last:
/// 40 units over the 40 ms from the first to the last, 1000 a second.
fn flick(k: *Kinetic, t0: u32) void {
    for (0..5) |i| k.sample(t0 +% @as(u32, @intCast(i)) * 10, .{ .x = 0, .y = 10 });
}

test "a flick carries on by tau times its speed, less the speed it stops at" {
    var k: Kinetic = .{};
    flick(&k, 1000);
    try testing.expect(k.release(1045, 0));
    var sum: f32 = 0;
    var now: u64 = 0;
    while (k.active()) {
        now += 16 * ms;
        sum += k.step(now).y;
    }
    // 0.325 s * (1000 - 10) units a second.
    try testing.expectApproxEqAbs(@as(f32, 321.75), sum, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 321.75), Kinetic.distance(.{ .x = 0, .y = 1000 }).y, 0.001);
    // It ran for tau * ln(1000 / 10), about a second and a half.
    try testing.expect(now >= 1496 * ms and now < 1520 * ms);
}

test "the distance does not depend on how the frames fall" {
    var a: Kinetic = .{};
    var b: Kinetic = .{};
    flick(&a, 0);
    flick(&b, 0);
    _ = a.release(45, 0);
    _ = b.release(45, 0);
    var sa: f32 = 0;
    var sb: f32 = 0;
    var now: u64 = 0;
    while (a.active()) : (now += 16 * ms) sa += a.step(now).y;
    // Irregular, with a dropped stretch of a third of a second.
    const gaps = [_]u64{ 7, 33, 16, 333, 1, 50, 16, 16, 900, 400 };
    now = 0;
    var i: usize = 0;
    while (b.active()) : (i += 1) {
        now += gaps[i % gaps.len] * ms;
        sb += b.step(now).y;
    }
    try testing.expectApproxEqAbs(sa, sb, 0.01);
}

test "fingers that rest before lifting, or move slowly, do not fling" {
    var k: Kinetic = .{};
    flick(&k, 0);
    // 60 ms after the last movement.
    try testing.expect(!k.release(100, 0));
    try testing.expect(!k.active());
    // 2 units every 40 ms is 50 a second.
    for (0..4) |i| k.sample(@as(u32, @intCast(i)) * 40, .{ .x = 0, .y = 2 });
    try testing.expect(!k.release(125, 0));
    // One movement alone has no duration to divide by.
    k.sample(500, .{ .x = 0, .y = 30 });
    try testing.expect(!k.release(505, 0));
}

test "the velocity is the last 100 ms of movement, in either direction and both axes" {
    var k: Kinetic = .{};
    // Slow for a while, then fast: the slow part is outside the window.
    for (0..10) |i| k.sample(@as(u32, @intCast(i)) * 20, .{ .x = 0, .y = 1 });
    for (0..6) |i| {
        const t = 200 + @as(u32, @intCast(i)) * 20;
        k.sample(t, .{ .x = -12, .y = 0 });
        k.sample(t, .{ .x = 0, .y = -16 });
    }
    // The x and the y of one movement arrive as two events with one stamp.
    try testing.expectEqual(@as(usize, 16), k.count);
    try testing.expect(k.release(305, 0));
    const v = k.fling.?.v;
    // From 200 to 300 ms: five movements after the first, 100 ms. The
    // sample at 180 ms is 120 ms before the last and outside.
    try testing.expectApproxEqAbs(@as(f32, -600), v.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, -800), v.y, 0.01);
    var sum: Point = .{ .x = 0, .y = 0 };
    var now: u64 = 0;
    while (k.active()) {
        now += 16 * ms;
        const d = k.step(now);
        sum.x += d.x;
        sum.y += d.y;
    }
    // 0.325 * (1000 - 10) along (-0.6, -0.8).
    try testing.expectApproxEqAbs(@as(f32, -193.05), sum.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, -257.4), sum.y, 0.01);
}

test "the fingers back on the pad, or a cancel, stop a fling where it is" {
    var k: Kinetic = .{};
    flick(&k, 0);
    _ = k.release(45, 0);
    const part = k.step(100 * ms).y;
    try testing.expect(part > 0 and part < 321.75);
    k.sample(2000, .{ .x = 0, .y = 1 });
    try testing.expect(!k.active());
    try testing.expectEqual(@as(f32, 0), k.step(200 * ms).y);
    flick(&k, 3000);
    _ = k.release(3045, 0);
    k.cancel();
    try testing.expectEqual(@as(f32, 0), k.step(16 * ms).y);
}

test "stamps that wrap round the 32-bit millisecond clock still give a velocity" {
    var k: Kinetic = .{};
    flick(&k, std.math.maxInt(u32) - 15);
    try testing.expect(k.release(@as(u32, std.math.maxInt(u32) - 15) +% 45, 0));
    try testing.expectApproxEqAbs(@as(f32, 1000), k.fling.?.v.y, 0.01);
}
