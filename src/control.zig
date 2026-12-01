//! What every control you press has in common.
//!
//! Four bits of interaction state and the order in which they win. This is
//! not a factoring done for tidiness: the precedence is a *policy*, and two
//! widgets that each wrote it out would be two places it could diverge. A
//! disabled check box that still lit up under the pointer, beside a disabled
//! button that correctly did not, is a visible inconsistency in one window --
//! and nothing in either widget's own tests would catch it, because each
//! would be self-consistent.
//!
//! The value a control carries is *not* here. A button has none, a check box
//! has `checked`, and a slider would have a number; those belong to the
//! widget. This is only what pressing and pointing at a thing does to how it
//! looks.

const std = @import("std");

const paint = @import("paint.zig");
const Color = paint.Color;

/// What the control is doing, as four bits the application sets.
///
/// Not an enum of five looks, because they are not exclusive: a control can
/// be focused and hovered and armed at once, and which of those wins is
/// `fillFor`'s single rule rather than something each call site decides.
pub const State = packed struct(u8) {
    hovered: bool = false,
    focused: bool = false,
    /// Held, with the pointer still over it. `focus.Press` reports this as
    /// `armed == node and over`.
    armed: bool = false,
    /// Set at `init`, or through the widget's own `setDisabled`, which also
    /// updates the accessibility node so the two cannot disagree.
    disabled: bool = false,
    _rest: u4 = 0,

    pub fn eql(a: State, b: State) bool {
        return @as(u8, @bitCast(a)) == @as(u8, @bitCast(b));
    }
};

/// The four colours a state can ask for.
pub const Fills = struct {
    resting: Color,
    /// Under the pointer. Not "lighter": whether a hover highlight should
    /// tint, lighten or raise a control has different answers per platform,
    /// so it is a colour here and not an operation.
    hovered: Color,
    /// Held down with the pointer still on it, which is the state in which
    /// letting go fires it.
    armed: Color,
    disabled: Color,
};

/// Which colour a state asks for: disabled, then armed, then hovered, then
/// resting.
///
/// Disabled beats everything -- a disabled control under the pointer does not
/// light up, and one that held focus when it was disabled does not keep the
/// ring. Armed beats hovered because it is strictly more specific: nothing
/// can be armed by a pointer that is not on it.
pub fn fillFor(f: Fills, st: State) Color {
    if (st.disabled) return f.disabled;
    if (st.armed) return f.armed;
    if (st.hovered) return f.hovered;
    return f.resting;
}

/// Whether the focus ring is drawn: focused, and not disabled.
pub fn ringed(st: State) bool {
    return st.focused and !st.disabled;
}

// ---------------------------------------------------------------------- tests

const testing = std.testing;

test "the most specific state wins, and a disabled one keeps no ring" {
    const f: Fills = .{
        .resting = Color.hex(0x111111),
        .hovered = Color.hex(0x222222),
        .armed = Color.hex(0x333333),
        .disabled = Color.hex(0x444444),
    };
    try testing.expectEqual(f.resting, fillFor(f, .{}));
    try testing.expectEqual(f.hovered, fillFor(f, .{ .hovered = true }));
    try testing.expectEqual(f.armed, fillFor(f, .{ .hovered = true, .armed = true }));
    try testing.expectEqual(f.disabled, fillFor(f, .{
        .hovered = true,
        .armed = true,
        .focused = true,
        .disabled = true,
    }));

    // Focus is a ring over whatever fill the pointer asked for, not a fill.
    try testing.expectEqual(f.resting, fillFor(f, .{ .focused = true }));
    try testing.expect(ringed(.{ .focused = true }));
    try testing.expect(!ringed(.{ .focused = true, .disabled = true }));
    try testing.expect(!ringed(.{ .hovered = true, .armed = true }));
}
