//! A push button.
//!
//! The second widget, and it answers a question the first one left open. A
//! text field does not own its box: the application builds the bordered,
//! padded rectangle around the text and hands it over, because a toolkit
//! that insists on drawing that rectangle is a toolkit you spend your time
//! fighting. A button *is* its box. There is nothing else to it -- the fill,
//! the rounding, the focus ring and the label inside are the button. So this
//! one builds its own, and that is the widget rather than a detail of it.
//!
//! ## One owner for the paint
//!
//! Before this existed, the demo's button had two. The window's generic
//! hover highlight saved whatever `Paint` it found on the element under the
//! pointer and wrote a tinted copy back; `paintFocus` recomputed the fill and
//! the ring from a captured original whenever focus or the press changed.
//! Neither knew about the other. Both were right in isolation. Driven through
//! one press, a probe printed this:
//!
//! ```
//! probe start            bg 4c7ef3  ring 000000 w 0
//! probe hovered          bg 3d4450  ring 000000 w 0
//! probe armed            bg 3a62c0  ring bfd3ff w 2
//! probe released         bg 4c7ef3  ring bfd3ff w 2
//! probe left (focused)   bg 4c7ef3  ring 000000 w 0
//! ```
//!
//! Line four: the press is over, the pointer has not moved, and the hover
//! tint is gone -- `paintFocus` wrote the plain fill over it, and the hover
//! code only re-tints when the element under the pointer *changes*, so the
//! button stays unlit until you move away and come back. Line five: the
//! pointer leaves, hover restores the paint it saved back on line one, and
//! the focus ring goes with it. The button still has the keyboard. Nothing
//! repairs it, because `paintFocus` runs on a focus or press change and a
//! pointer leaving is neither.
//!
//! Neither bug is a mistake in either piece of code. They are what two
//! owners of one `Paint` produce, and the fix is not a careful ordering --
//! it is that `state` is four bits in one place and `paintFor` is the only
//! function that turns them into a colour. A hover highlight that wants to
//! light this button asks it to; it does not reach for its paint.
//!
//! ## It does not shape its own text
//!
//! Same reason as the field, and the same `Shaper`: this module is in the
//! core and the core links nothing, so a caption arrives shaped by somebody
//! else's font. The shaper is optional here, which the field's is not,
//! because `tools/gpu_demo.zig` builds the whole interface with no fonts at
//! all on a backend with no glyph atlas -- `docs/demo-gpu-metal.png` is that
//! picture. With no shaper the label element is made and left empty and the
//! caller fills it; `label` is public for exactly that.
//!
//! ## What it does not do
//!
//! It does not decide that it was pressed. Arming on the press and firing on
//! a release over the same button is `focus.Press`, over the accessibility
//! tree, shared with every other button in the window and with the keyboard
//! path; a widget that re-implemented it would be a second answer to the
//! question of what a click means. This one is told the answer and paints it.

const std = @import("std");

const access = @import("access.zig");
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
const Justify = style_mod.Justify;
const Style = style_mod.Style;
const TextRun = glyph.TextRun;
const Tree = tree_mod.Tree;

/// The shaper a field takes, unchanged. Two widgets wanting the same four
/// bytes of indirection is the argument for it being one type.
pub const Shaper = text_field.Shaper;

/// How a button looks, in every state it has.
///
/// Colours and metrics in one struct because a caller sets them together: a
/// button's padding is as much a part of how it looks as its fill, and
/// splitting them would make two values that are always passed as a pair.
/// The defaults are the dark theme the demo uses, so that a caller who has
/// no opinion gets a button rather than a transparent rectangle.
pub const Look = struct {
    /// Resting.
    background: Color = Color.hex(0x4C7EF3),
    /// Under the pointer. Not merely lighter: whether a hover highlight on a
    /// button should tint, lighten or raise it is a question with different
    /// answers per platform, so it is a colour here and not an operation.
    hovered: Color = Color.hex(0x3D4450),
    /// Held down with the pointer still on it, which is the state in which
    /// letting go fires it. Beats `hovered`, because it is strictly more
    /// specific: a button cannot be armed by the pointer without being under
    /// it.
    armed: Color = Color.hex(0x3A62C0),
    /// Disabled, which beats everything. A disabled button under the pointer
    /// does not light up, and one that held focus when it was disabled does
    /// not keep the ring.
    disabled: Color = Color.hex(0x2A2D33),
    /// The caption.
    text: Color = Color.white,
    text_disabled: Color = Color.hex(0x6B7078),
    /// The keyboard focus ring, drawn as a border.
    ///
    /// A border is painted inside the bounds, so switching the ring on moves
    /// nothing: `border_width` is not a layout input, which `style.zig` is
    /// explicit about. It does inset the clip for children by its width, so a
    /// ring thicker than the padding would start cutting the caption -- hence
    /// the ring and the padding living in the same struct, where a caller can
    /// see both.
    ring: Color = Color.hex(0xBFD3FF),
    ring_width: f32 = 2,
    corner_radius: f32 = 6,
    /// Around the caption, on all four sides.
    padding: f32 = 6,
    /// Fixed height, or null to take it from the caption. Fixed is the
    /// common case: a row of buttons with different captions should not have
    /// different heights because one of them contains a `g`.
    height: ?f32 = 24,
};

/// What the button is doing, as four bits the application sets.
///
/// Not an enum of five looks, because they are not exclusive: a button can
/// be focused and hovered and armed at once, and which of those wins is
/// `paintFor`'s single rule rather than something each call site decides.
pub const State = packed struct(u8) {
    hovered: bool = false,
    focused: bool = false,
    /// Held, with the pointer still over it. `focus.Press` reports this as
    /// `armed == node and over`.
    armed: bool = false,
    /// Set at `init`. Changing it later is not offered yet; see `Button`.
    disabled: bool = false,
    _rest: u4 = 0,

    pub fn eql(a: State, b: State) bool {
        return @as(u8, @bitCast(a)) == @as(u8, @bitCast(b));
    }
};

/// The whole policy: which state wins, and what each one paints.
///
/// Pure, and public, so a caller can see what a state will look like without
/// a tree and so the tests below are about the rule rather than about
/// plumbing.
pub fn paintFor(look: Look, st: State) Paint {
    const fill = if (st.disabled)
        look.disabled
    else if (st.armed)
        look.armed
    else if (st.hovered)
        look.hovered
    else
        look.background;
    const ringed = st.focused and !st.disabled;
    return .{
        .background = fill,
        .corner_radius = look.corner_radius,
        .border_color = if (ringed) look.ring else Color.transparent,
        .border_width = if (ringed) look.ring_width else 0,
    };
}

/// The style the box needs, merged over whatever layout the caller wants.
///
/// The four fields a button must control are overwritten and the rest of the
/// caller's `Style` is kept, so an application can say `.{ .flex_shrink = 0 }`
/// or `.{ .width = .{ .grow = 1 } }` without having to restate the padding.
fn styleFor(look: Look, base: Style) Style {
    var s = base;
    s.padding = look.padding;
    s.justify = .center;
    s.align_items = .center;
    if (look.height) |h| s.height = .{ .fixed = h };
    return s;
}

pub const Button = struct {
    /// The button. Public because a hit test's answer has to be compared
    /// against it, and because the application laid it out.
    box: Index,
    /// The caption's element. Public for the no-shaper case, where the
    /// caller puts something in it.
    label: Index,
    /// Its accessibility node, which the button registers itself. Write-once:
    /// `access.Tree` has no setter for a node's state, so a button cannot be
    /// disabled after it is built -- and making it so means emitting
    /// `object:state-changed:enabled` on the AT-SPI side and the matching
    /// notification on the macOS one, which is a change to two platform
    /// adapters, one of which cannot be run from here. `State.disabled` is
    /// therefore an `init` argument and nothing else. Named rather than
    /// half-done.
    node: NodeId,

    look: Look,
    state: State,
    /// The state the tree's `Paint` was last computed from, so a frame that
    /// changes nothing writes nothing. `null` until the first `refresh`.
    applied: ?State = null,

    /// Builds the box, registers the node, and shapes the caption into it.
    ///
    /// `at` is optional because a still renderer has no accessibility tree;
    /// with none, `node` is `no_node` and focus will never land here, which
    /// is correct for a picture.
    pub fn init(
        t: *Tree,
        at: ?*access.Tree,
        parent: Index,
        shaper: ?Shaper,
        caption: []const u8,
        look: Look,
        style: Style,
    ) !Button {
        var self: Button = .{
            .box = parent,
            .label = parent,
            .node = access.no_node,
            .look = look,
            .state = .{},
        };
        try self.attach(t, at, parent, shaper, caption, style);
        return self;
    }

    /// As `init`, but on an element tree that has been thrown away under the
    /// button, keeping `look` and `state`.
    ///
    /// The macOS demo rebuilds its whole tree on a display change, because
    /// the glyph runs in it were shaped for the old backing scale. A button
    /// that was focused and hovered before that still is; what has to be
    /// rebuilt is the elements and the node. The lesson is the field's:
    /// `init` returns by value, so nothing may point into `self` until the
    /// caller has moved it, which is why this takes everything as arguments
    /// rather than storing a parent and a caption to rebuild from.
    pub fn attach(
        self: *Button,
        t: *Tree,
        at: ?*access.Tree,
        parent: Index,
        shaper: ?Shaper,
        caption: []const u8,
        style: Style,
    ) !void {
        self.box = try t.appendChild(parent, styleFor(self.look, style));
        t.setPaint(self.box, paintFor(self.look, self.state));
        self.applied = self.state;

        // Registered before the caption's element exists, so the node for the
        // button is the only one here: the caption is not a thing of its own
        // to a screen reader, it is this button's name.
        self.node = if (at) |a| try a.add(t, self.box, .{
            .role = .button,
            .name = caption,
            .state = .{ .focusable = !self.state.disabled, .disabled = self.state.disabled },
        }) else access.no_node;

        self.label = try t.appendChild(self.box, .{ .flex_shrink = 0 });
        t.setPaint(self.label, .{
            .text_color = if (self.state.disabled) self.look.text_disabled else self.look.text,
        });
        if (shaper) |s| try t.setText(self.label, try s.shape(caption));
    }

    /// Whether `el` is this button or inside it: what a hit test's answer has
    /// to be put through, because the deepest element under the pointer is
    /// the caption and the button is its parent.
    pub fn contains(self: Button, t: *const Tree, el: Index) bool {
        return el != tree_mod.none and t.isWithin(el, self.box);
    }

    pub fn setHovered(self: *Button, on: bool) void {
        self.state.hovered = on;
    }

    pub fn setFocused(self: *Button, on: bool) void {
        self.state.focused = on;
    }

    pub fn setArmed(self: *Button, on: bool) void {
        self.state.armed = on;
    }

    /// The two bits `focus.zig` owns, from the values it reports. One call so
    /// that a window cannot update one and forget the other.
    pub fn setFocus(self: *Button, focused: NodeId, press: anytype) void {
        self.state.focused = self.node != access.no_node and focused == self.node;
        self.state.armed = self.node != access.no_node and press.armed == self.node and press.over;
    }

    /// Writes the paint, if the state it would be computed from has changed,
    /// and reports whether it did.
    ///
    /// Cheap enough to call every frame, which is the point: a hover
    /// highlight that runs per frame and a focus change that does not can
    /// both just call this. The return value is for a caller that redraws
    /// only when something changed.
    pub fn refresh(self: *Button, t: *Tree) bool {
        if (self.applied) |a| if (a.eql(self.state)) return false;
        t.setPaint(self.box, paintFor(self.look, self.state));
        self.applied = self.state;
        return true;
    }

    /// Enables or disables the button, and returns the accessibility state it
    /// had, which is what `atspi.Bridge.stateChanged` takes. A state equal to
    /// the one it has now means nothing moved, which is what comes back when
    /// the button was already in that state or has no node at all.
    ///
    /// **Focus is not moved.** `access.Tree.setState` drops focus from a node
    /// that can no longer hold it, because that is its own invariant, but
    /// where focus should go instead is policy -- GTK moves it to the next
    /// stop, a dialog may keep it nowhere -- and a window that moves it will
    /// tell its adapter anyway. `focus.next` from the disabled node finds the
    /// next stop, which is what a caller that wants GTK's behaviour calls.
    pub fn setDisabled(
        self: *Button,
        t: *Tree,
        at: ?*access.Tree,
        on: bool,
    ) access.State {
        // What the node's state will be, which is also what is returned when
        // nothing moves: a difference against itself is empty.
        const target: access.State = .{ .focusable = !on, .disabled = on };
        if (self.state.disabled == on) return target;
        self.state.disabled = on;
        // A press in flight is not armed on something that cannot fire.
        // `focus.Press.up` already refuses to activate a disabled node, so
        // this is about the fill rather than about the event; `hovered` and
        // `focused` are left alone because `paintFor` ignores both while
        // disabled and the pointer and the keyboard will say where they are
        // soon enough.
        if (on) self.state.armed = false;
        _ = self.refresh(t);
        t.setPaint(self.label, .{
            .text_color = if (on) self.look.text_disabled else self.look.text,
        });
        if (at) |a| if (self.node != access.no_node) {
            return a.setState(self.node, target);
        };
        return target;
    }

    /// Replaces the caption. The node's name is updated with it, because a
    /// button whose label and accessible name disagree is a button a screen
    /// reader describes wrongly.
    pub fn setCaption(
        self: *Button,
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

    /// What the fake measures a caption as, so a test states a width rather
    /// than recomputing one.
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

/// A tree with a row to put buttons in, and an accessibility tree over it.
/// Built in place: `shaper.ctx` points into `fake`, so a harness returned by
/// value would leave every button shaping through a dead stack frame.
const Harness = struct {
    t: Tree,
    at: access.Tree,
    fake: Fake = .{},
    row: Index,

    fn init(self: *Harness) !void {
        self.t = try Tree.init(testing.allocator);
        errdefer self.t.deinit();
        self.at = try access.Tree.init(testing.allocator, "w");
        self.fake = .{};
        self.row = try self.t.appendChild(self.t.root(), .{ .axis = .row, .gap = 8 });
    }

    fn deinit(self: *Harness) void {
        self.at.deinit();
        self.t.deinit();
    }

    fn button(self: *Harness, caption: []const u8, look: Look) !Button {
        return Button.init(&self.t, &self.at, self.row, self.fake.shaper(), caption, look, .{});
    }
};

test "a button starts out showing its caption, its colour and its name" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    var b = try h.button("Đồng ý", .{});
    h.t.layout(.{ .w = 200, .h = 60 });
    _ = h.t.flush();

    // The caption was shaped once, and the box is as wide as it plus padding.
    try testing.expectEqual(@as(usize, 1), h.fake.shapes);
    const caption_w = Fake.width("Đồng ý");
    try testing.expectEqual(caption_w, h.t.bounds(b.label).w);
    try testing.expectEqual(caption_w + 2 * 6, h.t.bounds(b.box).w);
    try testing.expectEqual(@as(f32, 24), h.t.bounds(b.box).h);

    // Resting: the plain fill and no ring.
    const p = h.t.paint(b.box);
    try testing.expectEqual(Color.hex(0x4C7EF3), p.background);
    try testing.expectEqual(@as(f32, 0), p.border_width);

    // And a screen reader is told one thing, a push button called that.
    const n = h.at.get(b.node).?;
    try testing.expectEqual(access.Role.button, n.role);
    try testing.expectEqualStrings("Đồng ý", n.name);
    try testing.expect(n.state.focusable and !n.state.disabled);
    try testing.expectEqual(@as(usize, 2), h.at.count()); // the window, and this
    _ = &b;
}

test "the state that wins is the most specific one" {
    const look: Look = .{};
    const rest = paintFor(look, .{});
    try testing.expectEqual(look.background, rest.background);
    try testing.expectEqual(@as(f32, 0), rest.border_width);

    // Focus is a ring over whatever fill the pointer asked for, not a fill.
    const focused = paintFor(look, .{ .focused = true });
    try testing.expectEqual(look.background, focused.background);
    try testing.expectEqual(look.ring, focused.border_color);
    try testing.expectEqual(look.ring_width, focused.border_width);

    try testing.expectEqual(look.hovered, paintFor(look, .{ .hovered = true }).background);
    // Armed beats hovered: it cannot be armed by a pointer that is elsewhere.
    try testing.expectEqual(
        look.armed,
        paintFor(look, .{ .hovered = true, .armed = true }).background,
    );
    // Disabled beats all three, and takes the ring with it.
    const dead = paintFor(look, .{
        .hovered = true,
        .armed = true,
        .focused = true,
        .disabled = true,
    });
    try testing.expectEqual(look.disabled, dead.background);
    try testing.expectEqual(@as(f32, 0), dead.border_width);
}

test "hover and focus do not overwrite each other, which is why the widget exists" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    var b = try h.button("OK", .{});
    h.t.layout(.{ .w = 200, .h = 60 });

    const Press = struct { armed: NodeId, over: bool };

    // The exact sequence the probe in this file's header drove through the
    // demo's two owners. Here each line is checked, not printed.
    b.setHovered(true);
    _ = b.refresh(&h.t);
    try testing.expectEqual(b.look.hovered, h.t.paint(b.box).background);

    // Pressed: focus arrives and the press arms. Armed fill, and the ring.
    b.setFocus(b.node, Press{ .armed = b.node, .over = true });
    _ = b.refresh(&h.t);
    try testing.expectEqual(b.look.armed, h.t.paint(b.box).background);
    try testing.expectEqual(b.look.ring_width, h.t.paint(b.box).border_width);

    // Released over it: it fires, focus stays, and the pointer has not moved,
    // so the hover fill comes back rather than the resting one. This is the
    // line that read `bg 4c7ef3` before.
    b.setFocus(b.node, Press{ .armed = access.no_node, .over = false });
    _ = b.refresh(&h.t);
    try testing.expectEqual(b.look.hovered, h.t.paint(b.box).background);
    try testing.expectEqual(b.look.ring_width, h.t.paint(b.box).border_width);

    // The pointer leaves. The ring stays, because the keyboard did. This is
    // the line that read `ring 000000 w 0` before.
    b.setHovered(false);
    _ = b.refresh(&h.t);
    try testing.expectEqual(b.look.background, h.t.paint(b.box).background);
    try testing.expectEqual(b.look.ring_width, h.t.paint(b.box).border_width);

    // And focus elsewhere finally takes it.
    b.setFocus(access.no_node, Press{ .armed = access.no_node, .over = false });
    _ = b.refresh(&h.t);
    try testing.expectEqual(@as(f32, 0), h.t.paint(b.box).border_width);
}

test "a frame that changes nothing does no layout and no paint" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    var b = try h.button("OK", .{});
    h.t.layout(.{ .w = 200, .h = 60 });
    _ = h.t.flush();

    // Hover is a colour, so even a change costs no layout at all.
    b.setHovered(true);
    try testing.expect(b.refresh(&h.t));
    try testing.expectEqual(@as(u32, 0), h.t.flush().total());

    // And a refresh with the same state does not write the paint either.
    try testing.expect(!b.refresh(&h.t));
    b.setHovered(true);
    try testing.expect(!b.refresh(&h.t));
}

test "a disabled button is disabled to the keyboard and to a screen reader" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    var b: Button = .{
        .box = h.row,
        .label = h.row,
        .node = access.no_node,
        .look = .{},
        .state = .{ .disabled = true },
    };
    try b.attach(&h.t, &h.at, h.row, h.fake.shaper(), "Không", .{});
    h.t.layout(.{ .w = 200, .h = 60 });

    const n = h.at.get(b.node).?;
    try testing.expect(n.state.disabled and !n.state.focusable);
    try testing.expectEqual(b.look.disabled, h.t.paint(b.box).background);
    try testing.expectEqual(b.look.text_disabled, h.t.paint(b.label).text_color);

    // Tab does not stop here, and a press on it does not take focus.
    try testing.expectEqual(@as(?NodeId, null), focus.next(&h.at, access.no_node, false, .{}));
    try testing.expectEqual(@as(?NodeId, null), focus.onPress(&h.at, b.node, .{}));
}

test "a button rebuilt on a new tree keeps the state it was in" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    var b = try h.button("OK", .{});
    b.setHovered(true);
    b.setFocused(true);
    _ = b.refresh(&h.t);

    // A display change: the tree goes, the button does not.
    h.t.deinit();
    h.at.deinit();
    h.t = try Tree.init(testing.allocator);
    h.at = try access.Tree.init(testing.allocator, "w");
    h.row = try h.t.appendChild(h.t.root(), .{ .axis = .row });
    try b.attach(&h.t, &h.at, h.row, h.fake.shaper(), "OK", .{});
    h.t.layout(.{ .w = 200, .h = 60 });

    // A new element in the new tree, with the caption inside it, and the
    // state it had before the tree went away.
    try testing.expectEqual(h.row, h.t.parentOf(b.box));
    try testing.expectEqual(b.box, h.t.parentOf(b.label));
    try testing.expectEqual(Fake.width("OK"), h.t.bounds(b.label).w);
    try testing.expectEqual(b.look.hovered, h.t.paint(b.box).background);
    try testing.expectEqual(b.look.ring_width, h.t.paint(b.box).border_width);
    try testing.expectEqualStrings("OK", h.at.get(b.node).?.name);
}

test "the caller's layout survives, and the button's own fields do not" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const look: Look = .{ .padding = 10, .height = null };
    const b = try Button.init(
        &h.t,
        &h.at,
        h.row,
        h.fake.shaper(),
        "OK",
        look,
        .{ .flex_shrink = 0, .width = .{ .fixed = 120 } },
    );
    h.t.layout(.{ .w = 300, .h = 60 });

    const s = h.t.style(b.box);
    try testing.expectEqual(@as(f32, 0), s.flex_shrink); // kept
    try testing.expectEqual(@as(f32, 10), s.padding); // overwritten
    try testing.expectEqual(Justify.center, s.justify);
    try testing.expectEqual(@as(f32, 120), h.t.bounds(b.box).w);
    // No fixed height: the caption's own, plus the padding.
    try testing.expectEqual(Fake.asc + Fake.desc + 20, h.t.bounds(b.box).h);
}

test "with no shaper the button is still a button, with an empty label" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const b = try Button.init(&h.t, &h.at, h.row, null, "OK", .{}, .{});
    h.t.layout(.{ .w = 200, .h = 60 });

    try testing.expectEqual(@as(usize, 0), h.fake.shapes);
    try testing.expectEqual(@as(f32, 0), h.t.bounds(b.label).w);
    // The box is still the fixed height, and still says what it is.
    try testing.expectEqual(@as(f32, 24), h.t.bounds(b.box).h);
    try testing.expectEqualStrings("OK", h.at.get(b.node).?.name);
}

test "a caption and the name a screen reader is told change together" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    var b = try h.button("OK", .{});
    try b.setCaption(&h.t, &h.at, h.fake.shaper(), "Thử lại");
    h.t.layout(.{ .w = 200, .h = 60 });

    try testing.expectEqualStrings("Thử lại", h.at.get(b.node).?.name);
    try testing.expectEqual(Fake.width("Thử lại"), h.t.bounds(b.label).w);
}

test "a button can be disabled after it is built, and says what changed" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    var b = try h.button("Đồng ý", .{});
    h.t.layout(.{ .w = 200, .h = 60 });
    h.at.setFocus(b.node);
    b.setFocus(b.node, .{ .armed = b.node, .over = true });
    _ = b.refresh(&h.t);
    try testing.expectEqual(b.look.armed, h.t.paint(b.box).background);

    // Disabled under a held pointer: the armed fill goes, the ring goes, and
    // the caption dims.
    const was = b.setDisabled(&h.t, &h.at, true);
    try testing.expect(!was.disabled and was.focusable); // it had been enabled
    try testing.expectEqual(b.look.disabled, h.t.paint(b.box).background);
    try testing.expectEqual(@as(f32, 0), h.t.paint(b.box).border_width);
    try testing.expectEqual(b.look.text_disabled, h.t.paint(b.label).text_color);

    // The keyboard and a screen reader agree with the picture.
    try testing.expectEqual(access.no_node, h.at.focus);
    try testing.expectEqual(@as(?NodeId, null), focus.next(&h.at, access.no_node, false, .{}));
    try testing.expect(h.at.get(b.node).?.state.disabled);

    // Enabled again: Tab stops here, and the two states come back.
    const was2 = b.setDisabled(&h.t, &h.at, false);
    try testing.expect(was2.disabled and !was2.focusable); // it had been disabled
    try testing.expectEqual(@as(?NodeId, b.node), focus.next(&h.at, access.no_node, false, .{}));
    try testing.expectEqual(b.look.text, h.t.paint(b.label).text_color);

    // Setting it to what it already is returns the state it already has, so
    // the difference an adapter takes is empty.
    const same = b.setDisabled(&h.t, &h.at, false);
    try testing.expectEqual(
        @as(u8, @bitCast(h.at.get(b.node).?.state)),
        @as(u8, @bitCast(same)),
    );
}

test "a disabled button that is let go of does not fire" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    var b = try h.button("OK", .{});
    var press: focus.Press = .{};
    try testing.expect(press.down(&h.at, b.node));

    // Disabled while held. `focus.Press` reads the tree, so the release over
    // the same element activates nothing -- which is why `setDisabled` only
    // has to deal with the fill.
    _ = b.setDisabled(&h.t, &h.at, true);
    try testing.expectEqual(@as(?NodeId, null), press.up(&h.at, b.node));
}
