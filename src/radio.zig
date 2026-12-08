//! Radio buttons: one choice out of several.
//!
//! The fifth widget, and the first one that is *several controls that only
//! make sense together*. A check box is a bit; this is a bit that unsets its
//! siblings, and that difference is the whole widget. It is also why the
//! focus layer had to learn something: a run of them is **one** Tab stop with
//! the arrow keys inside it, not one stop each, which is what every desktop
//! platform does and what stops five choices costing five Tabs to get past.
//!
//! ## It can draw its indicator, unlike the check box
//!
//! `check_box.zig` has a long note about not being able to draw a tick: the
//! renderer has a rounded rectangle and a glyph, and two strokes at an angle
//! are neither. A radio button is luckier. A circle **is** a rounded
//! rectangle, with the corner radius at half the side, so the ring and the
//! dot inside it are exactly what the primitives already draw. Nothing is
//! approximated here and nothing depends on which fonts are installed.
//!
//! ## The group owns the exclusivity, and nothing else
//!
//! `Group` holds the members and is the only thing that may change which is
//! chosen, because "exactly one" is an invariant over all of them and an
//! invariant with two owners is not an invariant. Each `Radio` is otherwise
//! an ordinary control: the four interaction bits are `control.zig`'s, shared
//! with the button and the check box so that a disabled radio and a disabled
//! button in one window cannot be painted by two different rules.
//!
//! It allocates nothing. The caller hands it the storage for its members,
//! which is why `init` takes a `[]Radio` buffer rather than an allocator, and
//! why there is no `deinit` to forget.
//!
//! ## The relations, which were not implemented when this was written
//!
//! ~~AT-SPI ties a group together with `member-of` relations, and this sends
//! none: the accessibility tree has no notion of a relation at all.~~ It has
//! two now, and both are sent: `member-of` between the buttons, and
//! `labelled-by` from each button to the **group**. The second is the
//! counter-intuitive one and it was measured rather than reasoned -- see the
//! comment at the `labelled_by` below, and `tools/a11y_speech.py`.
//!
//! What a screen reader gets is a `panel` -- AT-SPI has no radio *group*
//! role, which was read off the library rather than recalled -- containing
//! nodes with the `radio button` role, `checkable`, and `checked` on exactly
//! one of them. ~~That is enough to announce "radio button, checked, 2 of 3"
//! only as far as the role and state go; the "2 of 3" comes from the
//! relations, and it will not say it.~~ It says all of it: "Sắp xếp theo cỡ
//! not selected radio button 2 of 3", measured with `tools/a11y_speech.py`.
//!
//! The position is spoken for the **focused** button only --
//! `_generate_radio_button` returns before `_generate_position_in_list`
//! unless `AXUtilities.is_focused(obj)` -- so a listing of every control
//! shows it on one of the three and nothing on the other two. That is Orca's
//! rule, not a gap here, and it is worth knowing before reading a listing as
//! though a missing position meant a missing relation.

const std = @import("std");

const access = @import("access.zig");
const control = @import("control.zig");
const glyph = @import("glyph.zig");
const paint = @import("paint.zig");
const text_field = @import("text_field.zig");
const tree_mod = @import("tree.zig");

const Color = paint.Color;
const Index = tree_mod.Index;
const NodeId = access.NodeId;
const Paint = paint.Paint;
const Style = @import("style.zig").Style;
const Tree = tree_mod.Tree;

pub const Shaper = text_field.Shaper;
pub const State = control.State;

pub const Look = struct {
    /// The ring's inside, unchosen.
    circle: Color = Color.hex(0x2A2D33),
    /// The ring's inside when chosen. The dot sits on this.
    circle_chosen: Color = Color.hex(0x4C7EF3),
    circle_hovered: Color = Color.hex(0x3D4450),
    circle_armed: Color = Color.hex(0x3A62C0),
    circle_disabled: Color = Color.hex(0x24262B),
    /// The ring around it, always drawn: an unchosen circle with no outline
    /// is a hole.
    border: Color = Color.hex(0x5A6070),
    border_width: f32 = 1.5,
    dot: Color = Color.white,
    /// Not `dot`: the circle dims and the caption dims, and a dot left at
    /// full white is then the brightest thing in a control that is switched
    /// off. The check box learned this from a picture; this one did not have
    /// to.
    dot_disabled: Color = Color.hex(0x9AA0A6),
    text: Color = Color.white,
    text_disabled: Color = Color.hex(0x6B7078),
    ring: Color = Color.hex(0xBFD3FF),
    ring_width: f32 = 2,
    /// The indicator's diameter, the dot's inside it, and the gap to the
    /// caption.
    size: f32 = 16,
    dot_size: f32 = 8,
    gap: f32 = 8,
    /// Between the members of a group.
    spacing: f32 = 6,
    /// At least `ring_width`, so that switching the focus ring on moves
    /// nothing; see the same note in `check_box.zig`.
    padding: f32 = 2,
};

/// The indicator's paint. A circle is a rounded rectangle whose radius is
/// half its side, which is the one shape this renderer gives for free.
pub fn indicatorPaintFor(look: Look, st: State, chosen: bool) Paint {
    return .{
        .background = control.fillFor(.{
            .resting = if (chosen) look.circle_chosen else look.circle,
            .hovered = look.circle_hovered,
            .armed = look.circle_armed,
            .disabled = look.circle_disabled,
        }, st),
        .corner_radius = look.size / 2,
        .border_color = look.border,
        .border_width = look.border_width,
    };
}

/// The whole control's paint: the focus ring and nothing else, because the
/// fill belongs to the indicator.
pub fn framePaintFor(look: Look, st: State) Paint {
    const ringed = control.ringed(st);
    return .{
        .corner_radius = look.padding + look.size / 2,
        .border_color = if (ringed) look.ring else Color.transparent,
        .border_width = if (ringed) look.ring_width else 0,
    };
}

/// One choice. Built, painted and hit-tested on its own; which one is chosen
/// is `Group`'s, and `chosen` here is a copy to paint from rather than a
/// second place to set it.
pub const Radio = struct {
    box: Index = tree_mod.none,
    indicator: Index = tree_mod.none,
    dot: Index = tree_mod.none,
    label: Index = tree_mod.none,
    node: NodeId = access.no_node,
    state: State = .{},
    chosen: bool = false,
    applied: ?Applied = null,

    const Applied = struct {
        state: State,
        chosen: bool,

        fn eql(a: Applied, b: Applied) bool {
            return a.state.eql(b.state) and a.chosen == b.chosen;
        }
    };

    fn dotPaint(self: Radio, look: Look) Paint {
        return .{
            // Transparent rather than zero-sized, so choosing costs no
            // layout: a colour is not a layout input.
            .background = if (!self.chosen)
                Color.transparent
            else if (self.state.disabled)
                look.dot_disabled
            else
                look.dot,
            .corner_radius = look.dot_size / 2,
        };
    }

    pub fn contains(self: Radio, t: *const Tree, el: Index) bool {
        return el != tree_mod.none and t.isWithin(el, self.box);
    }

    /// Writes this member's paint if what it is computed from has changed,
    /// and says whether it did.
    pub fn refresh(self: *Radio, t: *Tree, look: Look) bool {
        const want: Applied = .{ .state = self.state, .chosen = self.chosen };
        if (self.applied) |a| if (a.eql(want)) return false;
        t.setPaint(self.box, framePaintFor(look, self.state));
        t.setPaint(self.indicator, indicatorPaintFor(look, self.state, self.chosen));
        t.setPaint(self.dot, self.dotPaint(look));
        self.applied = want;
        return true;
    }
};

/// The members, and the one rule that makes them a group.
pub const Group = struct {
    /// The container, and the node a screen reader is told about. Registered
    /// because `focus.zig` reads the group from the accessibility parent: an
    /// unregistered container would put these in with whatever else shares
    /// their nearest registered ancestor.
    box: Index,
    node: NodeId,
    items: []Radio,
    look: Look,
    /// Which member is chosen. Always a valid index: a group with no choice
    /// made is not a state this offers, because the platforms do not agree
    /// on what Tab and the arrows then do, and a demo is not the place to
    /// pick an answer.
    chosen: usize,

    /// `items` is the caller's storage for the members, one per caption, and
    /// it must outlive the group. Nothing here allocates.
    pub fn init(
        t: *Tree,
        at: ?*access.Tree,
        parent: Index,
        shaper: ?Shaper,
        name: []const u8,
        items: []Radio,
        captions: []const []const u8,
        chosen: usize,
        look: Look,
        style: Style,
    ) !Group {
        std.debug.assert(items.len == captions.len);
        std.debug.assert(captions.len > 0);
        std.debug.assert(chosen < captions.len);
        var self: Group = .{
            .box = parent,
            .node = access.no_node,
            .items = items,
            .look = look,
            .chosen = chosen,
        };
        try self.attach(t, at, parent, shaper, name, captions, style);
        return self;
    }

    pub fn attach(
        self: *Group,
        t: *Tree,
        at: ?*access.Tree,
        parent: Index,
        shaper: ?Shaper,
        name: []const u8,
        captions: []const []const u8,
        style: Style,
    ) !void {
        var frame = style;
        frame.axis = .col;
        frame.gap = self.look.spacing;
        self.box = try t.appendChild(parent, frame);

        self.node = if (at) |a| try a.add(t, self.box, .{
            .role = .group,
            .name = name,
            .state = .{},
        }) else access.no_node;

        for (self.items, captions, 0..) |*it, caption, i| {
            const disabled = it.state.disabled;
            it.* = .{ .state = .{ .disabled = disabled }, .chosen = i == self.chosen };

            var row = Style{};
            row.axis = .row;
            row.align_items = .center;
            row.gap = self.look.gap;
            row.padding = self.look.padding;
            row.flex_shrink = 0;
            it.box = try t.appendChild(self.box, row);
            t.setPaint(it.box, framePaintFor(self.look, it.state));

            // Registered before its parts, so this node is the only one
            // here: the caption is this control's name, not a thing of its
            // own.
            it.node = if (at) |a| try a.add(t, it.box, .{
                .role = .radio_button,
                .name = caption,
                // The group, and **not** whatever text on screen says
                // "Sắp xếp". That is the counter-intuitive half, and it was
                // measured rather than reasoned: Orca reads this relation
                // twice with different rules. `get_is_labelled_by` drops
                // targets that are ancestors of the object by default, and
                // that default is what the button's own name is built from;
                // `_generate_radio_button_group` asks again with
                // `exclude_ancestors=False` to find the group's label.
                //
                // So an ancestor target names the group and leaves the
                // button's name alone, and a target beside the button does
                // both -- which a screen reader reads out as the group label
                // twice. Pointed at a label that is not an ancestor, Orca
                // said "Gõ được thật Gõ được thật theo tên"; pointed here it
                // says "Sắp xếp theo tên". See `tools/a11y_speech.py`.
                .labelled_by = self.node,
                .state = .{
                    .focusable = !it.state.disabled,
                    .disabled = it.state.disabled,
                    .checked = it.chosen,
                },
            }) else access.no_node;

            it.indicator = try t.appendChild(it.box, .{
                .width = .{ .fixed = self.look.size },
                .height = .{ .fixed = self.look.size },
                .flex_shrink = 0,
                .justify = .center,
                .align_items = .center,
            });
            t.setPaint(it.indicator, indicatorPaintFor(self.look, it.state, it.chosen));

            it.dot = try t.appendChild(it.indicator, .{
                .width = .{ .fixed = self.look.dot_size },
                .height = .{ .fixed = self.look.dot_size },
                .flex_shrink = 0,
            });
            t.setPaint(it.dot, it.dotPaint(self.look));

            it.label = try t.appendChild(it.box, .{ .flex_shrink = 0 });
            t.setPaint(it.label, .{
                .text_color = if (it.state.disabled) self.look.text_disabled else self.look.text,
            });
            if (shaper) |sh| try t.setText(it.label, try sh.shape(caption));

            it.applied = .{ .state = it.state, .chosen = it.chosen };
        }
    }

    /// The member `el` is in, or null.
    pub fn indexOf(self: Group, t: *const Tree, el: Index) ?usize {
        for (self.items, 0..) |it, i| if (it.contains(t, el)) return i;
        return null;
    }

    /// The member carrying `node`, or null.
    pub fn indexOfNode(self: Group, node: NodeId) ?usize {
        if (node == access.no_node) return null;
        for (self.items, 0..) |it, i| if (it.node == node) return i;
        return null;
    }

    pub fn setHovered(self: *Group, t: *const Tree, el: Index) void {
        const on = self.indexOf(t, el);
        // Every member is told, not just the one under the pointer: leaving
        // one is as much a change as arriving on another, and a version that
        // stopped at the first hit would leave the one behind it lit.
        for (self.items, 0..) |*it, i| it.state.hovered = (on != null and on.? == i);
    }

    /// The two bits `focus.zig` owns, for every member at once.
    pub fn setFocus(self: *Group, focused: NodeId, press: anytype) void {
        for (self.items) |*it| {
            it.state.focused = it.node != access.no_node and focused == it.node;
            it.state.armed = it.node != access.no_node and press.armed == it.node and press.over;
        }
    }

    pub fn refresh(self: *Group, t: *Tree) bool {
        var wrote = false;
        for (self.items) |*it| wrote = it.refresh(t, self.look) or wrote;
        return wrote;
    }

    /// Chooses member `i`, unchoosing whichever was chosen, and returns the
    /// accessibility states the two of them had -- the one that lost it
    /// first, then the one that gained it -- for a bridge to turn into
    /// signals.
    ///
    /// Choosing the one already chosen, or a disabled one, moves nothing and
    /// says so by returning the states they still have. A bridge sends
    /// nothing for an empty difference, so the caller needs no check.
    pub fn choose(self: *Group, t: *Tree, at: ?*access.Tree, i: usize) [2]Moved {
        const was = self.chosen;
        var out: [2]Moved = .{
            .{ .node = self.items[was].node, .state = self.stateOf(was) },
            .{ .node = self.items[i].node, .state = self.stateOf(i) },
        };
        if (i == was or i >= self.items.len or self.items[i].state.disabled) return out;

        self.chosen = i;
        self.items[was].chosen = false;
        self.items[i].chosen = true;
        _ = self.refresh(t);
        if (at) |a| {
            if (self.items[was].node != access.no_node)
                out[0].state = a.setState(self.items[was].node, self.stateOf(was));
            if (self.items[i].node != access.no_node)
                out[1].state = a.setState(self.items[i].node, self.stateOf(i));
        }
        return out;
    }

    /// Enables or disables one member, keeping the choice: a group whose
    /// chosen member is disabled still has that choice, and a screen reader
    /// still has to be able to say so.
    pub fn setDisabled(self: *Group, t: *Tree, at: ?*access.Tree, i: usize, on: bool) Moved {
        var out: Moved = .{ .node = self.items[i].node, .state = self.stateOf(i) };
        if (self.items[i].state.disabled == on) return out;
        self.items[i].state.disabled = on;
        if (on) self.items[i].state.armed = false;
        _ = self.refresh(t);
        t.setPaint(self.items[i].label, .{
            .text_color = if (on) self.look.text_disabled else self.look.text,
        });
        out.state = .{ .focusable = !on, .disabled = on, .checked = self.items[i].chosen };
        if (at) |a| if (self.items[i].node != access.no_node) {
            out.state = a.setState(self.items[i].node, .{
                .focusable = !on,
                .disabled = on,
                .checked = self.items[i].chosen,
            });
        };
        return out;
    }

    fn stateOf(self: Group, i: usize) access.State {
        const it = self.items[i];
        return .{
            .focusable = !it.state.disabled,
            .disabled = it.state.disabled,
            .checked = it.chosen,
        };
    }

    /// A node and the accessibility state it had before a change.
    pub const Moved = struct {
        node: NodeId,
        state: access.State,
    };
};

// ---------------------------------------------------------------------- tests

const testing = std.testing;
const focus = @import("focus.zig");

const Harness = struct {
    t: Tree,
    at: access.Tree,
    items: [3]Radio,
    g: Group,

    fn init(self: *Harness, chosen: usize) !void {
        self.t = try Tree.init(testing.allocator);
        errdefer self.t.deinit();
        self.at = try access.Tree.init(testing.allocator, "w");
        errdefer self.at.deinit();
        self.items = .{ .{}, .{}, .{} };
        self.g = try Group.init(
            &self.t,
            &self.at,
            self.t.root(),
            null,
            "Kích thước",
            &self.items,
            &.{ "nhỏ", "vừa", "lớn" },
            chosen,
            .{},
            .{},
        );
        self.t.layout(.{ .w = 300, .h = 200 });
        _ = self.t.flush();
    }

    fn deinit(self: *Harness) void {
        self.at.deinit();
        self.t.deinit();
    }
};

test "exactly one is chosen, in the widget and in the accessibility tree" {
    var h: Harness = undefined;
    try h.init(1);
    defer h.deinit();

    for (h.g.items, 0..) |it, i| {
        try testing.expectEqual(i == 1, it.chosen);
        try testing.expectEqual(i == 1, h.at.get(it.node).?.state.checked);
        try testing.expectEqual(access.Role.radio_button, h.at.get(it.node).?.role);
    }
    try testing.expectEqual(h.g.look.circle_chosen, h.t.paint(h.g.items[1].indicator).background);
    try testing.expectEqual(h.g.look.circle, h.t.paint(h.g.items[0].indicator).background);
    // The dot is hidden by being transparent, not by being resized.
    try testing.expectEqual(Color.transparent, h.t.paint(h.g.items[0].dot).background);
    try testing.expectEqual(h.g.look.dot, h.t.paint(h.g.items[1].dot).background);
    try testing.expectEqual(h.g.look.dot_size, h.t.bounds(h.g.items[0].dot).w);

    // A circle, not a rounded square: the radius is half the side.
    try testing.expectEqual(h.g.look.size / 2, h.t.paint(h.g.items[0].indicator).corner_radius);
    try testing.expectEqual(h.g.look.dot_size / 2, h.t.paint(h.g.items[0].dot).corner_radius);
}

test "each button is labelled by the group, which is its ancestor on purpose" {
    var h: Harness = undefined;
    try h.init(1);
    defer h.deinit();

    // Every button, and the group itself rather than anything beside it.
    for (h.g.items) |it| {
        try testing.expectEqual(@as(?access.NodeId, h.g.node), h.at.get(it.node).?.labelled_by);
    }
    // The target's name is what a client reads off the relation, so it has
    // to be the group's label and not the button's caption -- Orca drops a
    // label whose name equals the object's own.
    try testing.expectEqualStrings("Kích thước", h.at.get(h.g.node).?.name);
    try testing.expect(!std.mem.eql(u8, h.at.get(h.g.node).?.name, h.at.get(h.g.items[0].node).?.name));

    // And it is an ancestor, which is the half that was measured rather than
    // reasoned: Orca excludes ancestors when it builds the object's own
    // name and includes them when it looks for the group's label, so this
    // relation names the group exactly once. A target beside the button
    // would be read out as the group label twice.
    var up = h.at.parent(h.g.items[0].node);
    var reaches_group = false;
    while (up) |id| : (up = h.at.parent(id)) {
        if (id == h.g.node) reaches_group = true;
    }
    try testing.expect(reaches_group);

    // Nothing else claims a label: the group is labelled by its own name,
    // not by itself, and a self-reference is the one thing every client
    // filters out.
    try testing.expectEqual(@as(?access.NodeId, null), h.at.get(h.g.node).?.labelled_by);
}

test "choosing one unchooses the other, and costs no layout" {
    var h: Harness = undefined;
    try h.init(0);
    defer h.deinit();

    const moved = h.g.choose(&h.t, &h.at, 2);
    try testing.expectEqual(@as(usize, 2), h.g.chosen);
    // The states they *had*: 0 was checked, 2 was not.
    try testing.expectEqual(h.g.items[0].node, moved[0].node);
    try testing.expect(moved[0].state.checked);
    try testing.expectEqual(h.g.items[2].node, moved[1].node);
    try testing.expect(!moved[1].state.checked);
    // And the states they have now, in the tree a screen reader reads.
    try testing.expect(!h.at.get(h.g.items[0].node).?.state.checked);
    try testing.expect(h.at.get(h.g.items[2].node).?.state.checked);
    // A value is a colour here, so none of that moved anything.
    try testing.expectEqual(@as(u32, 0), h.t.flush().total());

    // Choosing the one already chosen moves nothing, and says so by
    // answering with the state it still has.
    const again = h.g.choose(&h.t, &h.at, 2);
    try testing.expect(again[0].state.checked == again[1].state.checked);
    try testing.expectEqual(@as(usize, 2), h.g.chosen);
    try testing.expect(!h.g.refresh(&h.t));
}

test "the group is one Tab stop, and it is the chosen one" {
    var h: Harness = undefined;
    try h.init(1);
    defer h.deinit();

    // Forward from nothing: the chosen member and not the first.
    try testing.expectEqual(@as(?NodeId, h.g.items[1].node), focus.next(&h.at, access.no_node, false, .{}));
    // And it is the *only* stop: Tab from it comes back to it.
    try testing.expectEqual(@as(?NodeId, h.g.items[1].node), focus.next(&h.at, h.g.items[1].node, false, .{}));
    try testing.expectEqual(@as(?NodeId, h.g.items[1].node), focus.next(&h.at, h.g.items[1].node, true, .{}));

    // Choose another and the stop moves with it, which is what makes Tab
    // come back to where the user left the group.
    _ = h.g.choose(&h.t, &h.at, 2);
    try testing.expectEqual(@as(?NodeId, h.g.items[2].node), focus.next(&h.at, access.no_node, false, .{}));

    // A Mac without keyboard navigation turned on does not stop here at all.
    try testing.expectEqual(@as(?NodeId, null), focus.next(&h.at, access.no_node, false, .mac));
}

test "the arrows move inside the group and wrap, and leave other things alone" {
    var h: Harness = undefined;
    try h.init(0);
    defer h.deinit();

    try testing.expectEqual(@as(?NodeId, h.g.items[1].node), focus.arrow(&h.at, h.g.items[0].node, false));
    try testing.expectEqual(@as(?NodeId, h.g.items[2].node), focus.arrow(&h.at, h.g.items[1].node, false));
    // Wraps at both ends.
    try testing.expectEqual(@as(?NodeId, h.g.items[0].node), focus.arrow(&h.at, h.g.items[2].node, false));
    try testing.expectEqual(@as(?NodeId, h.g.items[2].node), focus.arrow(&h.at, h.g.items[0].node, true));

    // Not a group member: null, so the caller gives the key to whatever is
    // focused. A text field moves its caret with these same four keys.
    try testing.expectEqual(@as(?NodeId, null), focus.arrow(&h.at, h.g.node, false));
    try testing.expectEqual(@as(?NodeId, null), focus.arrow(&h.at, access.Tree.root, false));
    try testing.expectEqual(@as(?NodeId, null), focus.arrow(&h.at, access.no_node, false));
}

test "a disabled member is skipped by the arrows and cannot be chosen" {
    var h: Harness = undefined;
    try h.init(0);
    defer h.deinit();

    const was = h.g.setDisabled(&h.t, &h.at, 1, true);
    try testing.expect(!was.state.disabled);
    try testing.expect(h.at.get(h.g.items[1].node).?.state.disabled);
    try testing.expectEqual(h.g.look.text_disabled, h.t.paint(h.g.items[1].label).text_color);

    // The arrow steps over it in both directions.
    try testing.expectEqual(@as(?NodeId, h.g.items[2].node), focus.arrow(&h.at, h.g.items[0].node, false));
    try testing.expectEqual(@as(?NodeId, h.g.items[0].node), focus.arrow(&h.at, h.g.items[2].node, false));

    // And it cannot be chosen, by an arrow or by anything else.
    _ = h.g.choose(&h.t, &h.at, 1);
    try testing.expectEqual(@as(usize, 0), h.g.chosen);
    try testing.expect(!h.at.get(h.g.items[1].node).?.state.checked);

    // Enabled again, it is back in the walk.
    _ = h.g.setDisabled(&h.t, &h.at, 1, false);
    try testing.expectEqual(@as(?NodeId, h.g.items[1].node), focus.arrow(&h.at, h.g.items[0].node, false));
    try testing.expectEqual(h.g.look.text, h.t.paint(h.g.items[1].label).text_color);
}

test "disabling the chosen member keeps the choice, and the Tab stop with it" {
    var h: Harness = undefined;
    try h.init(1);
    defer h.deinit();

    _ = h.g.setDisabled(&h.t, &h.at, 1, true);
    try testing.expect(h.g.items[1].chosen);
    try testing.expect(h.at.get(h.g.items[1].node).?.state.checked);
    // It cannot take focus any more, so the stop falls to the first member
    // that can -- not to nothing, which would drop the group out of Tab.
    try testing.expectEqual(@as(?NodeId, h.g.items[0].node), focus.next(&h.at, access.no_node, false, .{}));
    // The dot dims with the rest of it rather than staying the brightest
    // thing in a switched-off control.
    try testing.expectEqual(h.g.look.dot_disabled, h.t.paint(h.g.items[1].dot).background);
}

test "the focus layer presses one without knowing what a radio button is" {
    var h: Harness = undefined;
    try h.init(0);
    defer h.deinit();

    // A press on the caption is a press on the control: the caption is not a
    // node, so `nodeAt` walks up to it.
    const node = focus.nodeAt(&h.at, &h.t, h.g.items[2].label);
    try testing.expectEqual(h.g.items[2].node, node);
    try testing.expectEqual(@as(?NodeId, h.g.items[2].node), focus.onPress(&h.at, node, .{}));
    // On a Mac it presses without taking focus, like every other control.
    try testing.expectEqual(@as(?NodeId, null), focus.onPress(&h.at, node, .mac));

    var press: focus.Press = .{};
    try testing.expect(press.down(&h.at, node));
    try testing.expectEqual(@as(?NodeId, h.g.items[2].node), press.up(&h.at, node));

    // Space activates it, and what that means is the caller's.
    const space = @import("keys.zig").KeyEvent.typed(" ");
    try testing.expect(focus.activates(&h.at, h.g.items[2].node, space));
    _ = h.g.choose(&h.t, &h.at, h.g.indexOfNode(h.g.items[2].node).?);
    try testing.expectEqual(@as(usize, 2), h.g.chosen);
}

test "the focus ring is on the whole member and does not move the caption" {
    var h: Harness = undefined;
    try h.init(0);
    defer h.deinit();

    const before = h.t.bounds(h.g.items[0].label);
    h.g.items[0].state.focused = true;
    try testing.expect(h.g.refresh(&h.t));
    _ = h.t.flush();
    try testing.expectEqual(h.g.look.ring_width, h.t.paint(h.g.items[0].box).border_width);
    try testing.expectEqual(h.g.look.ring, h.t.paint(h.g.items[0].box).border_color);
    // Only that member's.
    try testing.expectEqual(@as(f32, 0), h.t.paint(h.g.items[1].box).border_width);
    // Inside the padding, per side, so the caption neither moves nor clips.
    try testing.expect(h.g.look.ring_width <= h.g.look.padding);
    try testing.expectEqual(before, h.t.bounds(h.g.items[0].label));
}

test "with no accessibility tree it is still a group of radio buttons" {
    var t = try Tree.init(testing.allocator);
    defer t.deinit();
    var items: [2]Radio = .{ .{}, .{} };
    var g = try Group.init(&t, null, t.root(), null, "x", &items, &.{ "a", "b" }, 0, .{}, .{});
    t.layout(.{ .w = 200, .h = 100 });
    _ = t.flush();

    try testing.expectEqual(access.no_node, g.node);
    for (g.items) |it| try testing.expectEqual(access.no_node, it.node);
    // The exclusivity is the group's and does not need the tree.
    _ = g.choose(&t, null, 1);
    try testing.expectEqual(@as(usize, 1), g.chosen);
    try testing.expect(!g.items[0].chosen and g.items[1].chosen);
}
