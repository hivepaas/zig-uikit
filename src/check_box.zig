//! A check box.
//!
//! The third widget, and the first one that carries a *value*. A button has
//! nothing to remember between presses; a check box has one bit, and that
//! bit is the reason it is a different accessibility role rather than a
//! button that looks odd: a screen reader says "check box, checked", and the
//! two AT-SPI states behind that -- `checkable` and `checked` -- did not
//! exist in this toolkit until `access.State.checked` did.
//!
//! ## It cannot draw a tick, and does not pretend to
//!
//! The renderer has two primitives: a rounded rectangle and a glyph. There
//! is no path rendering and no rotation, so the two strokes of a tick cannot
//! be drawn. The obvious way out is to set one -- U+2713 -- through the
//! `Shaper`, and it is a trap: on this machine `NotoSans-Regular` has no
//! glyph for it, so it would come from whatever fallback face happens to be
//! installed, at CJK metrics, and on a machine with neither Noto CJK nor
//! DejaVu the check box would have no mark at all. A core control that
//! renders differently depending on which fonts a user installed is worse
//! than a plainer one that always renders.
//!
//! So the mark is an inner filled square, which is what the primitives can
//! draw and what some toolkits draw anyway. It is a limitation, stated
//! rather than hidden, and the thing that would fix it is path rendering --
//! which is a renderer change and not a widget.
//!
//! ## What it shares, and what is its own
//!
//! The four interaction bits and the order they win in are `control.zig`,
//! shared with the button so that a disabled check box and a disabled button
//! in one window cannot be painted by two different rules. `checked` is not
//! among them: it is a value, not an interaction, and it lives here.
//!
//! Arming on a press and firing on a release over the same control is
//! `focus.Press`, which knows nothing about this widget -- it asks
//! `access.isPressable`. What a press *means* is the caller's: a button
//! fires, a check box toggles. `toggle` is the three lines that happen then.

const std = @import("std");

const access = @import("access.zig");
const control = @import("control.zig");
const focus = @import("focus.zig");
const glyph = @import("glyph.zig");
const paint = @import("paint.zig");
const text_field = @import("text_field.zig");
const tree_mod = @import("tree.zig");

const Color = paint.Color;
const Index = tree_mod.Index;
const NodeId = access.NodeId;
const Paint = paint.Paint;
const style_mod = @import("style.zig");
const Style = style_mod.Style;
const TextRun = glyph.TextRun;
const Tree = tree_mod.Tree;

pub const Shaper = text_field.Shaper;
pub const State = control.State;

/// How a check box looks, in every state it has.
pub const Look = struct {
    /// The indicator, unchecked.
    box: Color = Color.hex(0x2A2D33),
    /// The indicator, checked. A filled accent square with the mark in it.
    box_checked: Color = Color.hex(0x4C7EF3),
    /// Under the pointer, whichever way it is set. One colour and not two,
    /// because a hover highlight that changed with the value would read as
    /// the value changing.
    box_hovered: Color = Color.hex(0x3D4450),
    /// Held, with the pointer still on it.
    box_armed: Color = Color.hex(0x3A62C0),
    box_disabled: Color = Color.hex(0x24262B),
    /// Around the indicator, always drawn: an unchecked box with no outline
    /// is a hole.
    border: Color = Color.hex(0x5A6070),
    border_width: f32 = 1.5,
    /// The mark inside the indicator when it is checked. An inner square,
    /// because this renderer cannot draw a tick; see the module comment.
    mark: Color = Color.white,
    /// The mark on a disabled check box, which is *not* `mark`: the box
    /// dims, the caption dims, and a mark left at full white then reads as
    /// the brightest thing in a control that is switched off. Nothing in a
    /// number caught that -- `docs/demo-check-box.png` did, which is why the
    /// picture exists.
    mark_disabled: Color = Color.hex(0x9AA0A6),
    /// The caption beside it.
    text: Color = Color.white,
    text_disabled: Color = Color.hex(0x6B7078),
    /// The keyboard focus ring, drawn as a border around the whole control --
    /// indicator and caption -- which is where GTK draws it.
    ring: Color = Color.hex(0xBFD3FF),
    ring_width: f32 = 2,
    /// The indicator's side, the mark's side inside it, and the gap between
    /// the indicator and the caption.
    size: f32 = 16,
    mark_size: f32 = 8,
    gap: f32 = 8,
    corner_radius: f32 = 4,
    /// Inside the ring, so switching the ring on does not move the caption:
    /// a border insets the clip for children by its own width *per side*,
    /// which `paint.zig` is explicit about, and layout places children
    /// `padding` in from each side. Keeping this at least `ring_width` is
    /// what makes focusing it cost no movement.
    ///
    /// **Equal to it, the clip edge and the caption's box coincide.** Glyph
    /// ink is not bounded by the advance width it is laid out in, so a
    /// caption whose last glyph overhangs would have that overhang cut by
    /// the ring and not when unfocused -- a focus ring changing the glyphs.
    /// The caption in `docs/demo-check-box.png` was measured both ways and
    /// ends on the same pixel in each, so it is not cut; a caption that
    /// needs the room raises this, which is why it is a field. Per-side
    /// padding would make the slack free, and `Style` has one number.
    padding: f32 = 2,
};

/// The indicator's paint for a state and a value.
pub fn indicatorPaintFor(look: Look, st: State, checked: bool) Paint {
    return .{
        .background = control.fillFor(.{
            .resting = if (checked) look.box_checked else look.box,
            .hovered = look.box_hovered,
            .armed = look.box_armed,
            .disabled = look.box_disabled,
        }, st),
        .corner_radius = look.corner_radius,
        .border_color = look.border,
        .border_width = look.border_width,
    };
}

/// The whole control's paint: nothing but the focus ring, because the fill
/// belongs to the indicator.
pub fn framePaintFor(look: Look, st: State) Paint {
    const ring = control.ringed(st);
    return .{
        .corner_radius = look.corner_radius + look.padding,
        .border_color = if (ring) look.ring else Color.transparent,
        .border_width = if (ring) look.ring_width else 0,
    };
}

pub const CheckBox = struct {
    /// The whole control: the indicator and the caption, and what a hit test's
    /// answer is compared against.
    box: Index,
    /// The square. Public because an application may want to know where it is.
    indicator: Index,
    /// The inner square that is the checked mark. Hidden by being painted in
    /// a transparent colour rather than by being resized, so a toggle is a
    /// paint change and costs no layout.
    mark: Index,
    /// The caption's element. Public for the no-shaper case, where the caller
    /// puts something in it.
    label: Index,
    /// Its accessibility node, which the check box registers itself.
    node: NodeId,

    look: Look,
    state: State,
    checked: bool,
    /// What the tree's paint was last computed from, so a frame that changes
    /// nothing writes nothing.
    applied: ?Applied = null,

    const Applied = struct {
        state: State,
        checked: bool,

        fn eql(a: Applied, b: Applied) bool {
            return a.state.eql(b.state) and a.checked == b.checked;
        }
    };

    pub fn init(
        t: *Tree,
        at: ?*access.Tree,
        parent: Index,
        shaper: ?Shaper,
        caption: []const u8,
        checked: bool,
        look: Look,
        style: Style,
    ) !CheckBox {
        var self: CheckBox = .{
            .box = parent,
            .indicator = parent,
            .mark = parent,
            .label = parent,
            .node = access.no_node,
            .look = look,
            .state = .{},
            .checked = checked,
        };
        try self.attach(t, at, parent, shaper, caption, style);
        return self;
    }

    /// As `init`, on an element tree that was thrown away under the control,
    /// keeping `look`, `state` and `checked`. The macOS demo does that on a
    /// display change; the lesson and the hazard are the field's.
    pub fn attach(
        self: *CheckBox,
        t: *Tree,
        at: ?*access.Tree,
        parent: Index,
        shaper: ?Shaper,
        caption: []const u8,
        style: Style,
    ) !void {
        var frame = style;
        frame.axis = .row;
        frame.align_items = .center;
        frame.gap = self.look.gap;
        frame.padding = self.look.padding;
        self.box = try t.appendChild(parent, frame);
        t.setPaint(self.box, framePaintFor(self.look, self.state));

        // Registered before its parts exist, so this node is the only one
        // here: the caption is not a thing of its own to a screen reader, it
        // is this control's name.
        self.node = if (at) |a| try a.add(t, self.box, .{
            .role = .check_box,
            .name = caption,
            .state = .{
                .focusable = !self.state.disabled,
                .disabled = self.state.disabled,
                .checked = self.checked,
            },
        }) else access.no_node;

        self.indicator = try t.appendChild(self.box, .{
            .width = .{ .fixed = self.look.size },
            .height = .{ .fixed = self.look.size },
            .flex_shrink = 0,
            .justify = .center,
            .align_items = .center,
        });
        t.setPaint(self.indicator, indicatorPaintFor(self.look, self.state, self.checked));

        self.mark = try t.appendChild(self.indicator, .{
            .width = .{ .fixed = self.look.mark_size },
            .height = .{ .fixed = self.look.mark_size },
            .flex_shrink = 0,
        });
        t.setPaint(self.mark, self.markPaint());

        self.label = try t.appendChild(self.box, .{ .flex_shrink = 0 });
        t.setPaint(self.label, .{
            .text_color = if (self.state.disabled) self.look.text_disabled else self.look.text,
        });
        if (shaper) |s| try t.setText(self.label, try s.shape(caption));

        self.applied = .{ .state = self.state, .checked = self.checked };
    }

    fn markPaint(self: CheckBox) Paint {
        return .{
            // Transparent rather than zero-sized: a colour is not a layout
            // input, so toggling costs no layout at all. Disabled dims it
            // instead of hiding it: the value is still the value, and a
            // screen reader still says "checked" -- see `setDisabled`.
            .background = if (!self.checked)
                Color.transparent
            else if (self.state.disabled)
                self.look.mark_disabled
            else
                self.look.mark,
            .corner_radius = self.look.corner_radius / 2,
        };
    }

    /// Whether `el` is this control or inside it: what a hit test's answer has
    /// to be put through, because the deepest element under the pointer is the
    /// mark or the caption and the control is above them.
    pub fn contains(self: CheckBox, t: *const Tree, el: Index) bool {
        return el != tree_mod.none and t.isWithin(el, self.box);
    }

    pub fn setHovered(self: *CheckBox, on: bool) void {
        self.state.hovered = on;
    }

    pub fn setFocused(self: *CheckBox, on: bool) void {
        self.state.focused = on;
    }

    /// The two bits `focus.zig` owns, from the values it reports. One call so
    /// that a window cannot update one and forget the other.
    pub fn setFocus(self: *CheckBox, focused: NodeId, press: anytype) void {
        self.state.focused = self.node != access.no_node and focused == self.node;
        self.state.armed = self.node != access.no_node and press.armed == self.node and press.over;
    }

    /// Writes the paint, if what it would be computed from has changed, and
    /// reports whether it did. Cheap enough to call every frame.
    pub fn refresh(self: *CheckBox, t: *Tree) bool {
        const want: Applied = .{ .state = self.state, .checked = self.checked };
        if (self.applied) |a| if (a.eql(want)) return false;
        t.setPaint(self.box, framePaintFor(self.look, self.state));
        t.setPaint(self.indicator, indicatorPaintFor(self.look, self.state, self.checked));
        t.setPaint(self.mark, self.markPaint());
        self.applied = want;
        return true;
    }

    /// Flips it, and returns the accessibility state it had, which is what
    /// `atspi.Bridge.stateChanged` takes. A disabled check box does not
    /// toggle, and says so by returning the state it still has.
    ///
    /// This is what a press on it *means*, and the caller decides when:
    /// `focus.Press.up` returning this node, or `focus.activates` on a Space.
    /// Neither of those knows what a check box is.
    pub fn toggle(self: *CheckBox, t: *Tree, at: ?*access.Tree) access.State {
        return self.setChecked(t, at, !self.checked);
    }

    pub fn setChecked(self: *CheckBox, t: *Tree, at: ?*access.Tree, on: bool) access.State {
        const target: access.State = .{
            .focusable = !self.state.disabled,
            .disabled = self.state.disabled,
            .checked = if (self.state.disabled) self.checked else on,
        };
        if (self.state.disabled or self.checked == on) return target;
        self.checked = on;
        _ = self.refresh(t);
        if (at) |a| if (self.node != access.no_node) return a.setState(self.node, target);
        return target;
    }

    /// Enables or disables it, and returns the accessibility state it had.
    /// The value is kept: a check box that was checked is still checked while
    /// it is disabled, which is what a screen reader has to be able to say.
    pub fn setDisabled(self: *CheckBox, t: *Tree, at: ?*access.Tree, on: bool) access.State {
        const target: access.State = .{
            .focusable = !on,
            .disabled = on,
            .checked = self.checked,
        };
        if (self.state.disabled == on) return target;
        self.state.disabled = on;
        if (on) self.state.armed = false;
        _ = self.refresh(t);
        t.setPaint(self.label, .{
            .text_color = if (on) self.look.text_disabled else self.look.text,
        });
        if (at) |a| if (self.node != access.no_node) return a.setState(self.node, target);
        return target;
    }

    /// Replaces the caption, and the name a screen reader is told with it.
    pub fn setCaption(
        self: *CheckBox,
        t: *Tree,
        at: ?*access.Tree,
        shaper: Shaper,
        caption: []const u8,
    ) !void {
        try t.setText(self.label, try shaper.shape(caption));
        if (at) |a| if (self.node != access.no_node) try a.setName(self.node, caption);
    }
};

// ---------------------------------------------------------------------- tests

const testing = std.testing;

/// Four units per codepoint, which is how a widget is tested with no font.
const Fake = struct {
    glyphs: [64]glyph.Glyph = undefined,
    shapes: usize = 0,

    const adv: f32 = 4;
    const asc: f32 = 8;
    const desc: f32 = 2;

    fn width(s: []const u8) f32 {
        const n = std.unicode.utf8CountCodepoints(s) catch s.len;
        return @as(f32, @floatFromInt(n)) * adv;
    }

    fn shaper(self: *Fake) Shaper {
        return .{ .ctx = self, .shapeFn = shapeFn, .line_height = asc + desc };
    }

    fn shapeFn(ctx: *anyopaque, s: []const u8) anyerror!TextRun {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.shapes += 1;
        var i: usize = 0;
        var k: usize = 0;
        while (i < s.len and k < self.glyphs.len) : (k += 1) {
            const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const x = @as(f32, @floatFromInt(k)) * adv;
            self.glyphs[k] = .{
                .dx = x,
                .dy = 0,
                .w = adv,
                .h = asc,
                .u0 = 0,
                .v0 = 0,
                .u1 = 1,
                .v1 = 1,
                .cluster = @intCast(i),
                .pen_x = x,
            };
            i += n;
        }
        return .{
            .glyphs = self.glyphs[0..k],
            .width = @as(f32, @floatFromInt(k)) * adv,
            .ascent = asc,
            .descent = desc,
        };
    }
};

/// Built in place: `shaper.ctx` points into `fake`, so a harness returned by
/// value would leave every control shaping through a dead stack frame.
const Harness = struct {
    t: Tree,
    at: access.Tree,
    fake: Fake = .{},
    col: Index,

    fn init(self: *Harness) !void {
        self.t = try Tree.init(testing.allocator);
        errdefer self.t.deinit();
        self.at = try access.Tree.init(testing.allocator, "w");
        self.fake = .{};
        self.col = try self.t.appendChild(self.t.root(), .{ .axis = .col, .gap = 8 });
    }

    fn deinit(self: *Harness) void {
        self.at.deinit();
        self.t.deinit();
    }

    fn make(self: *Harness, caption: []const u8, checked: bool) !CheckBox {
        return CheckBox.init(
            &self.t,
            &self.at,
            self.col,
            self.fake.shaper(),
            caption,
            checked,
            .{},
            .{},
        );
    }
};

test "a check box lays out as an indicator and a caption, and says what it is" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const c = try h.make("Tôi đồng ý", true);
    h.t.layout(.{ .w = 300, .h = 80 });
    _ = h.t.flush();

    try testing.expectEqual(@as(usize, 1), h.fake.shapes);
    const look: Look = .{};
    try testing.expectEqual(look.size, h.t.bounds(c.indicator).w);
    try testing.expectEqual(look.mark_size, h.t.bounds(c.mark).w);
    try testing.expectEqual(Fake.width("Tôi đồng ý"), h.t.bounds(c.label).w);
    // The indicator, the gap, the caption, and the padding on both sides.
    try testing.expectEqual(
        look.size + look.gap + Fake.width("Tôi đồng ý") + 2 * look.padding,
        h.t.bounds(c.box).w,
    );
    // The mark is centred in the indicator.
    const ind = h.t.bounds(c.indicator);
    const mk = h.t.bounds(c.mark);
    try testing.expectEqual(ind.x + (ind.w - mk.w) / 2, mk.x);
    try testing.expectEqual(ind.y + (ind.h - mk.h) / 2, mk.y);

    // One node, a check box, checked, and nothing for the caption.
    try testing.expectEqual(@as(usize, 2), h.at.count()); // the window, and this
    const n = h.at.get(c.node).?;
    try testing.expectEqual(access.Role.check_box, n.role);
    try testing.expectEqualStrings("Tôi đồng ý", n.name);
    try testing.expect(n.state.checked and n.state.focusable);
}

test "the value is a colour, so a toggle costs no layout" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    var c = try h.make("x", false);
    h.t.layout(.{ .w = 300, .h = 80 });
    _ = h.t.flush();

    const look: Look = .{};
    try testing.expectEqual(Color.transparent, h.t.paint(c.mark).background);
    try testing.expectEqual(look.box, h.t.paint(c.indicator).background);

    const was = c.toggle(&h.t, &h.at);
    try testing.expect(!was.checked); // it had been unchecked
    try testing.expectEqual(look.mark, h.t.paint(c.mark).background);
    try testing.expectEqual(look.box_checked, h.t.paint(c.indicator).background);
    try testing.expect(h.at.get(c.node).?.state.checked);

    // The mark did not resize and nothing moved.
    try testing.expectEqual(@as(u32, 0), h.t.flush().total());
    try testing.expectEqual(look.mark_size, h.t.bounds(c.mark).w);

    // And back.
    _ = c.toggle(&h.t, &h.at);
    try testing.expectEqual(Color.transparent, h.t.paint(c.mark).background);
    try testing.expect(!h.at.get(c.node).?.state.checked);
    try testing.expectEqual(@as(u32, 0), h.t.flush().total());

    // A refresh with nothing changed writes nothing.
    try testing.expect(!c.refresh(&h.t));
}

test "a hover highlight does not read as the value changing" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    var c = try h.make("x", false);
    h.t.layout(.{ .w = 300, .h = 80 });

    // The same hovered colour either way round, which is the point: a hover
    // that differed with the value would look like the value moving.
    c.setHovered(true);
    _ = c.refresh(&h.t);
    const hovered_unchecked = h.t.paint(c.indicator).background;
    _ = c.setChecked(&h.t, &h.at, true);
    try testing.expectEqual(hovered_unchecked, h.t.paint(c.indicator).background);
    // But the mark is there now, so the two states are still told apart.
    try testing.expectEqual(c.look.mark, h.t.paint(c.mark).background);
}

test "the focus ring is on the whole control, not on the square" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    var c = try h.make("x", false);
    h.t.layout(.{ .w = 300, .h = 80 });

    c.setFocused(true);
    _ = c.refresh(&h.t);
    try testing.expectEqual(c.look.ring_width, h.t.paint(c.box).border_width);
    try testing.expectEqual(c.look.ring, h.t.paint(c.box).border_color);
    // The indicator's own border is its outline and is always there, so the
    // ring cannot be confused with it.
    try testing.expectEqual(c.look.border_width, h.t.paint(c.indicator).border_width);
    try testing.expectEqual(c.look.border, h.t.paint(c.indicator).border_color);

    // The ring is inside the padding, so it cannot clip the caption: a
    // border insets the clip for children by its own width *per side*
    // (`scene.zig` intersects the clip with the bounds inset by
    // `border_width`), and layout places children `padding` in from each
    // side. So the invariant is per side, and this used to be written
    // `ring_width <= padding * 2`, which also passes for a padding of 1 and
    // a ring of 2 -- a ring that clips.
    try testing.expect(c.look.ring_width <= c.look.padding);

    // And the property itself, rather than the arithmetic behind it: the
    // caption sits inside the clip the ring leaves, and switching the ring
    // on does not move it. A focus ring that nudged the caption would be
    // visible as text jumping whenever Tab arrived.
    const ringed_at = h.t.bounds(c.label);
    const frame = h.t.bounds(c.box);
    try testing.expect(ringed_at.x >= frame.x + c.look.ring_width);
    try testing.expect(ringed_at.x + ringed_at.w <= frame.x + frame.w - c.look.ring_width);

    c.setFocused(false);
    _ = c.refresh(&h.t);
    h.t.layout(.{ .w = 300, .h = 80 });
    try testing.expectEqual(ringed_at, h.t.bounds(c.label));
    try testing.expectEqual(@as(f32, 0), h.t.paint(c.box).border_width);
}

test "a disabled check box keeps its value and does not toggle" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    var c = try h.make("x", true);
    h.t.layout(.{ .w = 300, .h = 80 });
    h.at.setFocus(c.node);

    const was = c.setDisabled(&h.t, &h.at, true);
    try testing.expect(!was.disabled and was.checked);
    try testing.expectEqual(c.look.box_disabled, h.t.paint(c.indicator).background);
    try testing.expectEqual(c.look.text_disabled, h.t.paint(c.label).text_color);
    // The mark dims with the rest of it. This went unasserted until a
    // picture of the six states showed a disabled box with the brightest
    // mark in the window; see `docs/demo-check-box.png`.
    try testing.expectEqual(c.look.mark_disabled, h.t.paint(c.mark).background);
    try testing.expect(!std.meta.eql(c.look.mark, c.look.mark_disabled));
    // Still checked, which a screen reader has to be able to say.
    try testing.expect(h.at.get(c.node).?.state.checked and h.at.get(c.node).?.state.disabled);
    try testing.expectEqual(access.no_node, h.at.focus);

    // A press on it does nothing, and so does a toggle.
    try testing.expectEqual(@as(?NodeId, null), focus.onPress(&h.at, c.node, .{}));
    _ = c.toggle(&h.t, &h.at);
    try testing.expect(c.checked);
    try testing.expect(h.at.get(c.node).?.state.checked);

    // Enabled again, with the value still there and the mark back.
    _ = c.setDisabled(&h.t, &h.at, false);
    try testing.expect(c.checked);
    try testing.expectEqual(c.look.box_checked, h.t.paint(c.indicator).background);
    try testing.expectEqual(c.look.mark, h.t.paint(c.mark).background);
    try testing.expectEqual(@as(?NodeId, c.node), focus.next(&h.at, access.no_node, false, .{}));
}

test "the focus layer presses a check box without knowing what one is" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    var c = try h.make("x", false);
    const mark_el = c.mark;
    h.t.layout(.{ .w = 300, .h = 80 });

    // A press on the mark inside the indicator is a press on the control:
    // neither of those is a node.
    try testing.expectEqual(c.node, focus.nodeAt(&h.at, &h.t, mark_el));
    try testing.expectEqual(@as(?NodeId, c.node), focus.onPress(&h.at, c.node, .{}));

    // Armed, held, and fired on the release -- the same machinery a button
    // uses, which asks `access.isPressable` and nothing else.
    var press: focus.Press = .{};
    try testing.expect(press.down(&h.at, focus.nodeAt(&h.at, &h.t, mark_el)));
    c.setFocus(c.node, press);
    _ = c.refresh(&h.t);
    try testing.expectEqual(c.look.box_armed, h.t.paint(c.indicator).background);
    try testing.expectEqual(@as(?NodeId, c.node), press.up(&h.at, c.node));

    // What the press means is this widget's.
    _ = c.toggle(&h.t, &h.at);
    try testing.expect(c.checked);

    // A release somewhere else cancels instead, and toggles nothing.
    try testing.expect(press.down(&h.at, c.node));
    try testing.expectEqual(@as(?NodeId, null), press.up(&h.at, access.Tree.root));
    try testing.expect(c.checked);
}

test "Tab reaches it, and a Mac without keyboard navigation does not" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const c = try h.make("x", false);
    // A field after it, so Tab without controls still has somewhere to go.
    const f_el = try h.t.appendChild(h.col, .{});
    const f = try h.at.add(&h.t, f_el, .{
        .role = .text_field,
        .name = "t",
        .state = .{ .focusable = true, .editable = true },
    });

    try testing.expectEqual(@as(?NodeId, c.node), focus.next(&h.at, access.no_node, false, .{}));
    try testing.expectEqual(@as(?NodeId, f), focus.next(&h.at, c.node, false, .{}));
    // On a Mac with keyboard navigation off, Tab skips it as it skips a
    // button. One System Settings switch, applied per control.
    try testing.expectEqual(@as(?NodeId, f), focus.next(&h.at, access.no_node, false, .mac));
    try testing.expectEqual(@as(?NodeId, f), focus.next(&h.at, f, false, .mac));
}

test "with no shaper it is still a check box, with an empty caption" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const c = try CheckBox.init(&h.t, &h.at, h.col, null, "x", true, .{}, .{});
    h.t.layout(.{ .w = 300, .h = 80 });

    try testing.expectEqual(@as(usize, 0), h.fake.shapes);
    try testing.expectEqual(@as(f32, 0), h.t.bounds(c.label).w);
    try testing.expectEqual(c.look.size, h.t.bounds(c.indicator).w);
    try testing.expect(h.at.get(c.node).?.state.checked);
}

test "a check box rebuilt on a new tree keeps its value and its state" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    var c = try h.make("x", true);
    c.setHovered(true);
    c.setFocused(true);
    _ = c.refresh(&h.t);

    h.t.deinit();
    h.at.deinit();
    h.t = try Tree.init(testing.allocator);
    h.at = try access.Tree.init(testing.allocator, "w");
    h.col = try h.t.appendChild(h.t.root(), .{ .axis = .col });
    try c.attach(&h.t, &h.at, h.col, h.fake.shaper(), "x", .{});
    h.t.layout(.{ .w = 300, .h = 80 });

    try testing.expect(c.checked);
    try testing.expectEqual(c.look.mark, h.t.paint(c.mark).background);
    try testing.expectEqual(c.look.ring_width, h.t.paint(c.box).border_width);
    try testing.expect(h.at.get(c.node).?.state.checked);
}
