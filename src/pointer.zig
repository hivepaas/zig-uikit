//! The pointer, as a platform hands it to an application: a press, the
//! pointer moving with the button down, and the release, each at a point in
//! layout units. And the one rule some platforms leave to the client:
//! counting clicks.
//!
//! In core and linking nothing, like `keys.zig`. A Mac counts clicks itself
//! and says so in every event; Wayland and X11 send a press and a timestamp
//! and leave the counting to whoever receives it, which is why GTK has a
//! double-click time setting and AppKit's is the system's. `Clicks` is that
//! counting, here once rather than in each backend that needs it.

const std = @import("std");

const geometry = @import("geometry.zig");
const Point = geometry.Point;

pub const Kind = enum { down, dragged, up };

/// A left-button event, in layout units.
pub const Event = struct {
    kind: Kind,
    p: Point,
    /// Which click of a run this press is: two selects a word, three the lot.
    /// Meaningful on `down`; the other kinds carry the press's.
    clicks: u32 = 1,
    /// Shift was held: a press extends the selection instead of moving it.
    shift: bool = false,
};

/// Pointer events waiting to be drained, oldest first.
///
/// A queue for the reason the keyboard has one: a press and its release can
/// both arrive within one frame, and a "button is down" flag read once a
/// frame misses the click entirely. Unlike keystrokes, consecutive drags are
/// merged -- a drag is a position, and the pointer can report several
/// hundred a second, so only the newest of a run is worth a hit test.
pub fn Ring(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        events: [capacity]Event = undefined,
        head: usize = 0,
        count: usize = 0,
        /// Events the queue had no room for. Never reset by the queue.
        dropped: u32 = 0,

        pub fn push(self: *Self, ev: Event) void {
            if (ev.kind == .dragged and self.count > 0) {
                const last = &self.events[(self.head + self.count - 1) % capacity];
                if (last.kind == .dragged) {
                    last.* = ev;
                    return;
                }
            }
            if (self.count == capacity) {
                self.dropped += 1;
                return;
            }
            self.events[(self.head + self.count) % capacity] = ev;
            self.count += 1;
        }

        pub fn pop(self: *Self) ?Event {
            if (self.count == 0) return null;
            const ev = self.events[self.head];
            self.head = (self.head + 1) % capacity;
            self.count -= 1;
            return ev;
        }

        pub fn len(self: *const Self) usize {
            return self.count;
        }
    };
}

pub const Queue = Ring(32);

/// Counts clicks from presses and their times.
///
/// A press is the next click of a run when it comes soon enough after the
/// last and near enough to it; otherwise it starts a run of one. The
/// defaults are GTK's (`gtk-double-click-time` 400 ms,
/// `gtk-double-click-distance` 5), which is what a Linux user's hands
/// already expect; a backend that can read the user's setting should set
/// them from it.
pub const Clicks = struct {
    interval_ms: u32 = 400,
    /// In layout units, on each axis: a hand that moved a few pixels between
    /// two clicks still meant one double-click.
    distance: f32 = 5,

    count: u32 = 0,
    last_ms: u32 = 0,
    last: Point = .{},

    /// The click count of a press at `ms` milliseconds, at `p`.
    ///
    /// The times are the compositor's, a 32-bit millisecond clock that wraps
    /// every 49 days, so the difference is taken wrapping: a double-click
    /// across the wrap is still one.
    pub fn press(self: *Clicks, ms: u32, p: Point) u32 {
        const near = @abs(p.x - self.last.x) <= self.distance and @abs(p.y - self.last.y) <= self.distance;
        const soon = ms -% self.last_ms <= self.interval_ms;
        self.count = if (self.count > 0 and near and soon) self.count + 1 else 1;
        self.last_ms = ms;
        self.last = p;
        return self.count;
    }
};

// ---------------------------------------------------------------------- tests

const testing = std.testing;

test "two presses close in time and place are a double-click, and a third a triple" {
    var c: Clicks = .{};
    try testing.expectEqual(@as(u32, 1), c.press(1000, .{ .x = 10, .y = 10 }));
    try testing.expectEqual(@as(u32, 2), c.press(1200, .{ .x = 12, .y = 9 }));
    try testing.expectEqual(@as(u32, 3), c.press(1500, .{ .x = 12, .y = 9 }));
}

test "a press too late or too far starts a new run" {
    var c: Clicks = .{};
    _ = c.press(1000, .{ .x = 10, .y = 10 });
    // 401 ms: one past the interval.
    try testing.expectEqual(@as(u32, 1), c.press(1401, .{ .x = 10, .y = 10 }));
    // In time, and six units away on one axis.
    try testing.expectEqual(@as(u32, 1), c.press(1500, .{ .x = 16, .y = 10 }));
    try testing.expectEqual(@as(u32, 2), c.press(1600, .{ .x = 16, .y = 10 }));
}

test "a double-click across the clock's wrap is still one" {
    var c: Clicks = .{};
    _ = c.press(std.math.maxInt(u32) - 100, .{});
    try testing.expectEqual(@as(u32, 2), c.press(100, .{}));
}

test "the queue keeps presses and releases and merges a run of drags" {
    var q = Ring(4){};
    q.push(.{ .kind = .down, .p = .{ .x = 1 } });
    q.push(.{ .kind = .dragged, .p = .{ .x = 2 } });
    q.push(.{ .kind = .dragged, .p = .{ .x = 3 } });
    q.push(.{ .kind = .dragged, .p = .{ .x = 4 } });
    q.push(.{ .kind = .up, .p = .{ .x = 4 } });
    // A down then an up: not merged, whatever they share.
    q.push(.{ .kind = .down, .p = .{ .x = 5 } });
    try testing.expectEqual(@as(usize, 4), q.len());
    try testing.expectEqual(Kind.down, q.pop().?.kind);
    const d = q.pop().?;
    try testing.expectEqual(Kind.dragged, d.kind);
    try testing.expectEqual(@as(f32, 4), d.p.x);
    try testing.expectEqual(Kind.up, q.pop().?.kind);
    try testing.expectEqual(Kind.down, q.pop().?.kind);
    try testing.expectEqual(@as(?Event, null), q.pop());

    // Full: dropped and counted, never written over the oldest.
    for (0..5) |_| q.push(.{ .kind = .down, .p = .{} });
    try testing.expectEqual(@as(u32, 1), q.dropped);
}
