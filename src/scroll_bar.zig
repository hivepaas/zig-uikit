//! A scroll bar you can see and drag.
//!
//! The fourth widget, and the first one that is a *view of something else*.
//! A button has no value, a check box has its own bit, a text field owns its
//! document -- this owns nothing. Where the content is scrolled to lives in
//! `Style.scroll_x` and `Style.scroll_y` of the element that clips, because
//! that is what layout reads when it places the children, and a bar that kept
//! a second copy would be the two-owners bug this repository already has a
//! scar from (see `src/button.zig`). So `metrics` is computed from the tree
//! every time it is asked, and dragging the thumb calls `Tree.scrollBy`.
//!
//! ## It is a sibling of the box it scrolls, never a child
//!
//! `tree.zig` places an out-of-flow child of a scroll box *with* the content,
//! as CSS does, so that a popover anchored to a row follows the row. A bar
//! parented to the box it scrolls would therefore slide away as the content
//! moved. `attach` takes the element it scrolls as a separate argument for
//! exactly this reason: the bar goes beside that element, and `scrolls` only
//! says what to read and what to move.
//!
//! ## The arithmetic, which is where scroll bars go wrong
//!
//! The thumb is not `offset / content` of the way down. It is `offset /
//! range` of the way down **the travel**, where the travel is the track
//! minus the thumb's own length. Getting that wrong gives a thumb that runs
//! off the end of its track at the bottom of the document, which is the
//! classic version of this bug, and it only shows up at the very end of the
//! scroll where a casual test does not look. `Metrics.offsetAt` is the exact
//! inverse, so a drag and the redraw that follows it agree.
//!
//! A minimum thumb length makes those two stop being simple proportions of
//! each other -- a long document's thumb would otherwise be a few pixels
//! tall -- and in the limit it eats the whole track, at which point there is
//! nowhere to drag to. `travel == 0` is then a drag that must do *nothing*,
//! not a drag that divides by zero or snaps to the top.
//!
//! ## An accessibility node, now that there is something behind it
//!
//! It was deliberately not one for as long as this toolkit had no value
//! interface: AT-SPI's `scroll bar` role is only useful with one behind it,
//! and a node announced as a scroll bar that then answers nothing when asked
//! where it is scrolled to is worse than no node at all.
//!
//! There is one now, and the node is registered on the **track**, because the
//! extents a screen reader is told are the whole bar's -- the thumb is a part
//! of this control and not a control of its own.
//!
//! The value is `access.ValueSource`, which holds the *scrolled element* and
//! not a number. That is the same decision as the rest of this file: a copy
//! of the offset here would be the two-owners bug, and a copy in the
//! accessibility tree would be a screen reader told where the list used to
//! be. There is no `setValue` to forget to call, because there is nothing to
//! set.
//!
//! What a client cannot do is scroll: `CurrentValue` is `readwrite` in the
//! interface and the bridge answers an error, because it holds the layout
//! tree as `*const`. See `src/platform/atspi.zig`.

const std = @import("std");

const access = @import("access.zig");
const paint = @import("paint.zig");
const style_mod = @import("style.zig");
const tree_mod = @import("tree.zig");

const Color = paint.Color;
const Index = tree_mod.Index;
const Paint = paint.Paint;
const Point = @import("geometry.zig").Point;
const Style = style_mod.Style;
const Tree = tree_mod.Tree;

/// Which way it scrolls. Both are the same arithmetic on a different
/// coordinate, which is why `Metrics` has no idea which one it is for.
pub const Axis = enum { vertical, horizontal };

pub const Look = struct {
    /// The groove. Transparent is a legitimate choice -- an overlay bar
    /// usually has none -- and is why this is a colour rather than a flag.
    track: Color = Color.hex(0x24262B),
    thumb: Color = Color.hex(0x4A4F58),
    thumb_hovered: Color = Color.hex(0x5E646F),
    /// Held, whether or not the pointer is still over it: a drag keeps the
    /// thumb even when the pointer wanders off the bar, which is what makes
    /// a scroll bar usable at the edge of a screen.
    thumb_dragged: Color = Color.hex(0x7A818E),
    /// Across the bar: its width when vertical, its height when horizontal.
    thickness: f32 = 10,
    /// The thumb never gets shorter than this, however long the content is.
    /// Without it a thousand-row list has a thumb a pixel tall.
    min_thumb: f32 = 24,
    corner_radius: f32 = 4,
    /// Between the thumb and the edges of the track.
    padding: f32 = 2,
};

/// Where the thumb goes, in one dimension. Pure arithmetic: no tree, no
/// element, no axis.
pub const Metrics = struct {
    /// The length the thumb moves in, which is the bar's inner length.
    track: f32,
    /// The thumb's own length along the track.
    thumb: f32,
    /// The thumb's distance from the start of the track.
    pos: f32,
    /// How far the content can be scrolled: `content - viewport`, or zero
    /// when it all fits.
    range: f32,

    /// The distance the thumb can move. Zero when the thumb fills the track,
    /// which happens when everything fits *and* when a long document's thumb
    /// has been pushed up to `min_thumb` on a short track.
    pub fn travel(m: Metrics) f32 {
        return @max(0, m.track - m.thumb);
    }

    /// Whether there is anything to scroll. A bar that is not needed is
    /// still laid out -- hiding it would move the content it sits beside,
    /// and that is the application's decision, not this one's.
    pub fn needed(m: Metrics) bool {
        return m.range > 0;
    }

    /// The scroll offset a thumb sitting at `pos` means: the exact inverse
    /// of how `pos` was computed from an offset.
    ///
    /// Zero travel answers zero *range* worth of scrolling, which the caller
    /// must read as "do not move", not as "go to the top". `ScrollBar.drag`
    /// is where that distinction is made, because here there is no previous
    /// offset to leave alone.
    pub fn offsetAt(m: Metrics, pos: f32) f32 {
        const t = m.travel();
        if (t <= 0) return 0;
        return m.range * std.math.clamp(pos, 0, t) / t;
    }
};

/// The thumb's length and position for one scrolled box.
///
/// `content` is the full length of what is inside, `viewport` the length
/// that shows, `offset` how far it is scrolled.
pub fn metricsOf(look: Look, track: f32, viewport: f32, content: f32, offset: f32) Metrics {
    const range = @max(0, content - viewport);
    // `content <= 0` is an empty box, and `viewport >= content` is a box
    // whose content fits: both are a full-length thumb and no range, and
    // both would divide by zero if written as a proportion.
    const want: f32 = if (content > 0 and viewport < content)
        track * viewport / content
    else
        track;
    const thumb = std.math.clamp(want, @min(look.min_thumb, track), track);
    const travel = @max(0, track - thumb);
    const pos = if (range > 0 and travel > 0)
        travel * std.math.clamp(offset, 0, range) / range
    else
        0;
    return .{ .track = track, .thumb = thumb, .pos = pos, .range = range };
}

pub const ScrollBar = struct {
    /// The groove, and what a hit test's answer is compared against.
    track: Index,
    thumb: Index,
    /// The element whose content this scrolls. **Not this bar's parent**:
    /// see the module comment.
    scrolls: Index,
    axis: Axis,

    look: Look,
    /// This bar as a screen reader sees it, or `no_node` when there is no
    /// accessibility tree. See the module comment: it is a node *because*
    /// there is a value interface behind it now.
    node: access.NodeId = access.no_node,
    hovered: bool = false,
    /// Where inside the thumb the pointer took hold, so that the point it
    /// grabbed stays under it for the whole drag. A thumb that jumped so
    /// that its middle went to the pointer would lurch on the first press.
    grab: ?f32 = null,
    applied: ?Applied = null,

    const Applied = struct {
        thumb: f32,
        pos: f32,
        hovered: bool,
        dragging: bool,

        fn eql(a: Applied, b: Applied) bool {
            return a.thumb == b.thumb and a.pos == b.pos and
                a.hovered == b.hovered and a.dragging == b.dragging;
        }
    };

    pub fn init(
        t: *Tree,
        at: ?*access.Tree,
        parent: Index,
        scrolls: Index,
        axis: Axis,
        name: []const u8,
        look: Look,
        style: Style,
    ) !ScrollBar {
        var self: ScrollBar = .{
            .track = parent,
            .thumb = parent,
            .scrolls = scrolls,
            .axis = axis,
            .look = look,
        };
        try self.attach(t, at, parent, name, style);
        return self;
    }

    /// As `init`, on an element tree thrown away under the bar. It keeps
    /// nothing across it, because it holds nothing: the scroll position is
    /// the scrolled element's and survives on its own.
    ///
    /// The bar is sized across its axis and asks to grow along it. Growing
    /// is a main-axis idea, so that only reaches it when the parent's axis
    /// runs the same way -- and a vertical bar's parent is usually a `row`,
    /// where the height comes from the parent's `align_items` instead. This
    /// engine defaults that to `.start` and not to CSS's `stretch`, so the
    /// row holding a box and a bar has to say `.align_items = .stretch` or
    /// the bar comes out with no length at all. It is said here because it
    /// is the first thing that goes wrong.
    pub fn attach(
        self: *ScrollBar,
        t: *Tree,
        at: ?*access.Tree,
        parent: Index,
        name: []const u8,
        style: Style,
    ) !void {
        var frame = style;
        frame.padding = self.look.padding;
        switch (self.axis) {
            .vertical => {
                frame.width = .{ .fixed = self.look.thickness };
                frame.height = .{ .grow = 1 };
            },
            .horizontal => {
                frame.width = .{ .grow = 1 };
                frame.height = .{ .fixed = self.look.thickness };
            },
        }
        frame.flex_shrink = 0;
        self.track = try t.appendChild(parent, frame);
        t.setPaint(self.track, .{
            .background = self.look.track,
            .corner_radius = self.look.corner_radius,
        });

        // Out of flow so that moving it is a `top` (or `left`) and not a
        // re-run of a line of children. The track has one child and no
        // scroll of its own, so this is placed from the track's padded
        // origin and stays there.
        self.thumb = try t.appendChild(self.track, .{
            .position = .absolute,
            .width = switch (self.axis) {
                .vertical => .{ .grow = 1 },
                .horizontal => .{ .fixed = 0 },
            },
            .height = switch (self.axis) {
                .vertical => .{ .fixed = 0 },
                .horizontal => .{ .grow = 1 },
            },
        });
        t.setPaint(self.thumb, self.thumbPaint());

        // On the track, not the thumb. The extents a screen reader is told
        // are the whole bar's, which is the thing to find with a pointer or
        // flat review; the thumb is a part of this control and not a control
        // of its own. The value is where the *scrolled* element is scrolled
        // to -- read live, which is the whole reason this node can exist at
        // all without the two-owners bug the module comment is about.
        self.node = if (at) |a| try a.add(t, self.track, .{
            .role = .scroll_bar,
            .name = name,
            .value = switch (self.axis) {
                .vertical => .{ .scroll_y = self.scrolls },
                .horizontal => .{ .scroll_x = self.scrolls },
            },
        }) else access.no_node;

        self.applied = null;
    }

    fn thumbPaint(self: ScrollBar) Paint {
        return .{
            .background = if (self.grab != null)
                self.look.thumb_dragged
            else if (self.hovered)
                self.look.thumb_hovered
            else
                self.look.thumb,
            .corner_radius = self.look.corner_radius,
        };
    }

    /// The length of the track the thumb moves in: the bar's own length,
    /// less its padding at both ends.
    fn trackLength(self: ScrollBar, t: *const Tree) f32 {
        const b = t.bounds(self.track);
        const len: f32 = switch (self.axis) {
            .vertical => b.h,
            .horizontal => b.w,
        };
        return @max(0, len - self.look.padding * 2);
    }

    /// What the thumb should look like right now, read out of the tree.
    ///
    /// Asked and not remembered: the wheel, a key, and this bar all move the
    /// same number, and only one of them is this bar.
    pub fn metrics(self: ScrollBar, t: *const Tree) Metrics {
        const box = t.bounds(self.scrolls);
        const pad = t.style(self.scrolls).padding;
        const content = t.scrollExtent(self.scrolls);
        const s = t.style(self.scrolls);
        return switch (self.axis) {
            .vertical => metricsOf(
                self.look,
                self.trackLength(t),
                @max(0, box.h - pad * 2),
                content.h,
                s.scroll_y,
            ),
            .horizontal => metricsOf(
                self.look,
                self.trackLength(t),
                @max(0, box.w - pad * 2),
                content.w,
                s.scroll_x,
            ),
        };
    }

    /// Whether `el` is this bar or inside it.
    pub fn contains(self: ScrollBar, t: *const Tree, el: Index) bool {
        return el != tree_mod.none and t.isWithin(el, self.track);
    }

    /// Whether `el` is the thumb, as opposed to the groove around it. A
    /// press on the groove pages; a press on the thumb drags.
    pub fn onThumb(self: ScrollBar, t: *const Tree, el: Index) bool {
        return el != tree_mod.none and t.isWithin(el, self.thumb);
    }

    pub fn setHovered(self: *ScrollBar, on: bool) void {
        self.hovered = on;
    }

    pub fn dragging(self: ScrollBar) bool {
        return self.grab != null;
    }

    /// The coordinate of `p` along the track, relative to the track's start.
    fn along(self: ScrollBar, t: *const Tree, p: Point) f32 {
        const b = t.bounds(self.track);
        return switch (self.axis) {
            .vertical => p.y - b.y - self.look.padding,
            .horizontal => p.x - b.x - self.look.padding,
        };
    }

    /// Takes hold of the thumb if `p` is on it, and says whether it did.
    ///
    /// The grab is kept as a distance into the thumb so that the point the
    /// pointer took hold of stays under it. A press on the groove is not a
    /// grab: ask `pageFrom` for what that means instead.
    pub fn press(self: *ScrollBar, t: *const Tree, p: Point) bool {
        const m = self.metrics(t);
        if (!m.needed()) return false;
        const at = self.along(t, p);
        if (at < m.pos or at > m.pos + m.thumb) return false;
        self.grab = at - m.pos;
        return true;
    }

    /// How far a press on the groove at `p` should scroll: one viewport
    /// towards it, or zero if `p` is on the thumb.
    ///
    /// A page and not a jump to the point. Which of the two a platform does
    /// by default is a real disagreement -- and one this repository has not
    /// measured, so it is the caller's to choose rather than something
    /// claimed here. `Metrics.offsetAt` is the other answer, ready made.
    pub fn pageFrom(self: ScrollBar, t: *const Tree, p: Point) f32 {
        const m = self.metrics(t);
        if (!m.needed()) return 0;
        const at = self.along(t, p);
        const box = t.bounds(self.scrolls);
        const pad = t.style(self.scrolls).padding;
        const viewport: f32 = switch (self.axis) {
            .vertical => @max(0, box.h - pad * 2),
            .horizontal => @max(0, box.w - pad * 2),
        };
        if (at < m.pos) return -viewport;
        if (at > m.pos + m.thumb) return viewport;
        return 0;
    }

    /// Pages the box one viewport towards `p`, and reports how far it moved.
    ///
    /// `pageFrom` is the same question without the scroll, for a caller that
    /// wants the number. This exists so that the *axis* is decided once,
    /// here, where it is a field: a caller holding two bars over one box
    /// would otherwise have to work out which of `scrollBy`'s two arguments
    /// each of them moves, and a caller that got it the wrong way round
    /// would page the list sideways with nothing looking broken until it
    /// did.
    pub fn page(self: ScrollBar, t: *Tree, p: Point) !f32 {
        const by = self.pageFrom(t, p);
        if (by == 0) return 0;
        return switch (self.axis) {
            .vertical => (try t.scrollBy(self.scrolls, 0, by)).y,
            .horizontal => (try t.scrollBy(self.scrolls, by, 0)).x,
        };
    }

    /// Drags the thumb to follow `p`, scrolling the box, and reports how far
    /// the content actually moved.
    ///
    /// Zero when nothing is held, and zero when the thumb fills the track --
    /// which is the case that must not be written as "scroll to
    /// `offsetAt(pos)`", because `offsetAt` of a zero travel is zero and
    /// that would throw the content to the top on a drag that should do
    /// nothing at all.
    pub fn drag(self: *ScrollBar, t: *Tree, p: Point) !f32 {
        const g = self.grab orelse return 0;
        const m = self.metrics(t);
        if (m.travel() <= 0) return 0;
        const want = m.offsetAt(self.along(t, p) - g);
        const now = switch (self.axis) {
            .vertical => t.style(self.scrolls).scroll_y,
            .horizontal => t.style(self.scrolls).scroll_x,
        };
        const moved = switch (self.axis) {
            .vertical => (try t.scrollBy(self.scrolls, 0, want - now)).y,
            .horizontal => (try t.scrollBy(self.scrolls, want - now, 0)).x,
        };
        return moved;
    }

    pub fn release(self: *ScrollBar) void {
        self.grab = null;
    }

    /// Writes the thumb's size, position and colour, if any of them has
    /// changed, and reports whether it did.
    ///
    /// A size and a position are layout inputs, unlike the check box's mark,
    /// which is why this can cost a reposition. It costs one only when the
    /// thumb really moved: a frame in which nothing scrolled writes nothing.
    pub fn refresh(self: *ScrollBar, t: *Tree) !bool {
        const m = self.metrics(t);
        const want: Applied = .{
            .thumb = m.thumb,
            .pos = m.pos,
            .hovered = self.hovered,
            .dragging = self.grab != null,
        };
        if (self.applied) |a| if (a.eql(want)) return false;

        var s = t.style(self.thumb);
        switch (self.axis) {
            .vertical => {
                s.height = .{ .fixed = m.thumb };
                s.top = m.pos;
            },
            .horizontal => {
                s.width = .{ .fixed = m.thumb };
                s.left = m.pos;
            },
        }
        try t.setStyle(self.thumb, s);
        t.setPaint(self.thumb, self.thumbPaint());
        self.applied = want;
        return true;
    }
};

// ---------------------------------------------------------------------- tests

const testing = std.testing;

test "the thumb ends exactly at the end of its track, and comes back" {
    const look: Look = .{ .min_thumb = 0 };
    // A 200-unit track showing 100 of 400: a quarter-length thumb.
    const top = metricsOf(look, 200, 100, 400, 0);
    try testing.expectEqual(@as(f32, 50), top.thumb);
    try testing.expectEqual(@as(f32, 0), top.pos);
    try testing.expectEqual(@as(f32, 300), top.range);
    try testing.expectEqual(@as(f32, 150), top.travel());

    // Scrolled to the end, the thumb's *far edge* is the track's far edge.
    // Written as `offset / content * track` -- the version this is here to
    // rule out -- `pos` would be 150 as well, and the thumb would stick 50
    // units out of the bottom of its own groove.
    const end = metricsOf(look, 200, 100, 400, 300);
    try testing.expectEqual(@as(f32, 150), end.pos);
    try testing.expectEqual(@as(f32, 200), end.pos + end.thumb);

    // And the inverse is exact at both ends and in the middle.
    try testing.expectEqual(@as(f32, 0), end.offsetAt(0));
    try testing.expectEqual(@as(f32, 300), end.offsetAt(150));
    try testing.expectEqual(@as(f32, 150), end.offsetAt(75));

    // Past either end it clamps rather than running away.
    try testing.expectEqual(@as(f32, 0), end.offsetAt(-40));
    try testing.expectEqual(@as(f32, 300), end.offsetAt(400));
}

test "a round trip through the thumb's position is the identity" {
    const look: Look = .{ .min_thumb = 24 };
    // A long list, so the minimum thumb is doing the work and the two are
    // no longer simple proportions of each other.
    var offset: f32 = 0;
    while (offset <= 4800) : (offset += 97) {
        const m = metricsOf(look, 180, 200, 5000, offset);
        try testing.expectApproxEqAbs(offset, m.offsetAt(m.pos), 0.001);
    }
}

test "content that fits has a full thumb, no range and no travel" {
    const look: Look = .{};
    const m = metricsOf(look, 200, 300, 120, 0);
    try testing.expectEqual(@as(f32, 200), m.thumb);
    try testing.expectEqual(@as(f32, 0), m.range);
    try testing.expectEqual(@as(f32, 0), m.travel());
    try testing.expect(!m.needed());

    // An empty box is the same answer and not a division by zero.
    const empty = metricsOf(look, 200, 300, 0, 0);
    try testing.expectEqual(@as(f32, 200), empty.thumb);
    try testing.expect(!empty.needed());
}

test "a minimum thumb longer than the track leaves nowhere to drag" {
    const look: Look = .{ .min_thumb = 400 };
    const m = metricsOf(look, 60, 100, 10_000, 5000);
    // Clamped to the track, not to the minimum: a thumb cannot be longer
    // than the groove it is in.
    try testing.expectEqual(@as(f32, 60), m.thumb);
    try testing.expectEqual(@as(f32, 0), m.travel());
    try testing.expect(m.needed());
    // There is a range, so this is *not* "nothing to scroll" -- but there is
    // no travel, so the thumb says nothing about where in it we are. A
    // caller that read this as an offset would jump the content to the top.
    try testing.expectEqual(@as(f32, 0), m.offsetAt(30));
}

/// A scrolled box with `rows` rows of `row_h`, and a bar beside it.
const Harness = struct {
    t: Tree,
    box: Index,
    bar: ScrollBar,

    axis: Axis,

    /// The same box and the same arithmetic along either axis. Built
    /// transposed rather than with a second harness, so that a horizontal
    /// bar is run by the same assertions as a vertical one instead of by a
    /// weaker copy of them -- which is what the only-vertical version of
    /// this left `ScrollBar`'s horizontal arm as for four widgets' worth of
    /// history: compiled, and covered by nothing.
    fn init(self: *Harness, axis: Axis, rows: usize, row_h: f32, bar_look: Look) !void {
        self.t = try Tree.init(testing.allocator);
        errdefer self.t.deinit();
        self.axis = axis;
        // The container runs across the bar: a vertical bar sits beside its
        // box in a row, a horizontal one below it in a column. (`Axis` here
        // is the bar's; the layout engine's is the other one.)
        const row = try self.t.appendChild(self.t.root(), .{
            .axis = switch (axis) {
                .vertical => .row,
                .horizontal => .col,
            },
            .width = .{ .grow = 1 },
            .height = .{ .grow = 1 },
            .align_items = .stretch,
        });
        self.box = try self.t.appendChild(row, .{
            .axis = switch (axis) {
                .vertical => .col,
                .horizontal => .row,
            },
            .width = .{ .grow = 1 },
            .height = .{ .grow = 1 },
        });
        self.t.setPaint(self.box, .{ .clip_children = true });
        for (0..rows) |_| {
            _ = try self.t.appendChild(self.box, switch (axis) {
                .vertical => .{ .height = .{ .fixed = row_h }, .flex_shrink = 0 },
                .horizontal => .{ .width = .{ .fixed = row_h }, .flex_shrink = 0 },
            });
        }
        self.bar = try ScrollBar.init(&self.t, null, row, self.box, axis, "", bar_look, .{});
        try self.t.setStyle(self.t.root(), .{
            .axis = switch (axis) {
                .vertical => .col,
                .horizontal => .row,
            },
            .align_items = .stretch,
        });
    }

    fn deinit(self: *Harness) void {
        self.t.deinit();
    }

    /// A point on the bar, `d` units along its track.
    fn at(self: *Harness, d: f32) Point {
        const b = self.t.bounds(self.bar.track);
        return switch (self.axis) {
            .vertical => .{ .x = b.x + b.w / 2, .y = b.y + self.bar.look.padding + d },
            .horizontal => .{ .x = b.x + self.bar.look.padding + d, .y = b.y + b.h / 2 },
        };
    }

    /// Where the box is scrolled to, on the bar's axis.
    fn offset(self: *Harness) f32 {
        const st = self.t.style(self.box);
        return switch (self.axis) {
            .vertical => st.scroll_y,
            .horizontal => st.scroll_x,
        };
    }

    /// Scrolls the box `by` along the bar's axis.
    fn scrollAlong(self: *Harness, by: f32) !void {
        _ = switch (self.axis) {
            .vertical => try self.t.scrollBy(self.box, 0, by),
            .horizontal => try self.t.scrollBy(self.box, by, 0),
        };
    }

    /// What the tree says the box can scroll, on the bar's axis.
    fn range(self: *Harness) f32 {
        const r = self.t.scrollRange(self.box);
        return switch (self.axis) {
            .vertical => r.h,
            .horizontal => r.w,
        };
    }

    /// The viewport the layout is run at, transposed with the axis, so that
    /// both directions see the same 200-across-by-260-along box.
    fn layout(self: *Harness, across: f32, along_len: f32) void {
        self.t.layout(switch (self.axis) {
            .vertical => .{ .w = across, .h = along_len },
            .horizontal => .{ .w = along_len, .h = across },
        });
    }
};

test "the bar reads the box it scrolls and does not remember anything" {
    // Both directions, through the same assertions: the arithmetic is
    // one coordinate's and the harness is built transposed, so a
    // horizontal bar is not a weaker copy of this test but this test.
    for ([_]Axis{ .vertical, .horizontal }) |axis| {
        var h: Harness = undefined;
        try h.init(axis, 20, 26, .{ .padding = 0, .min_thumb = 0 });
        defer h.deinit();
        h.layout(200, 260);
        _ = h.t.flush();

        // 20 rows of 26 is 520 of content in a 260-high box.
        const m = h.bar.metrics(&h.t);
        try testing.expectEqual(@as(f32, 260), m.track);
        try testing.expectEqual(@as(f32, 130), m.thumb);
        try testing.expectEqual(@as(f32, 260), m.range);
        try testing.expectEqual(@as(f32, 0), m.pos);

        // Scrolled by something that is not this bar -- a wheel, a key -- and
        // the bar knows, because it never had its own copy to go stale.
        try h.scrollAlong(260);
        _ = h.t.flush();
        const end = h.bar.metrics(&h.t);
        try testing.expectEqual(@as(f32, 130), end.pos);
        try testing.expectEqual(end.track, end.pos + end.thumb);
    }
}

test "the bar's range and the tree's are the same number" {
    // Both directions, through the same assertions: the arithmetic is
    // one coordinate's and the harness is built transposed, so a
    // horizontal bar is not a weaker copy of this test but this test.
    for ([_]Axis{ .vertical, .horizontal }) |axis| {
        var h: Harness = undefined;
        try h.init(axis, 20, 26, .{ .padding = 0, .min_thumb = 0 });
        defer h.deinit();
        h.layout(200, 260);
        _ = h.t.flush();

        // `metricsOf` works the range out from the viewport and the content it
        // is handed, and `Tree.scrollRange` works it out from the tree. They are
        // the same quantity computed twice, which is why this is asserted rather
        // than assumed: the accessibility value interface reports the second one
        // as a scroll bar's maximum, and a screen reader saying 100% a hundred
        // units before the end would be the symptom.
        try testing.expectEqual(h.range(), h.bar.metrics(&h.t).range);

        // Mid-scroll, and at the end, where an off-by-padding shows.
        try h.scrollAlong(130);
        _ = h.t.flush();
        try testing.expectEqual(h.range(), h.bar.metrics(&h.t).range);
        try h.scrollAlong(10_000);
        _ = h.t.flush();
        try testing.expectEqual(h.range(), h.bar.metrics(&h.t).range);
        try testing.expectEqual(h.range(), h.offset());

        // With padding on the scrolled box, which is where an off-by-padding
        // would be: both have to take it off the viewport, once.
        var padded = h.t.style(h.box);
        padded.padding = 12;
        try h.t.setStyle(h.box, padded);
        h.layout(200, 260);
        _ = h.t.flush();
        const r = h.range();
        try testing.expectEqual(r, h.bar.metrics(&h.t).range);
        // And it is not the same number as before, so the assertion above is not
        // passing because the padding went unread by both.
        try testing.expectEqual(@as(f32, 520 - (260 - 24)), r);
    }
}

test "dragging the thumb scrolls the box, keeping the grabbed point under the pointer" {
    // Both directions, through the same assertions: the arithmetic is
    // one coordinate's and the harness is built transposed, so a
    // horizontal bar is not a weaker copy of this test but this test.
    for ([_]Axis{ .vertical, .horizontal }) |axis| {
        var h: Harness = undefined;
        try h.init(axis, 20, 26, .{ .padding = 0, .min_thumb = 0 });
        defer h.deinit();
        h.layout(200, 260);
        _ = try h.bar.refresh(&h.t);
        _ = h.t.flush();

        // Taken hold of 100 units down a 130-long thumb, which is deliberately
        // not its middle: a bar that re-centred the thumb on the pointer would
        // pass every test that grabbed it in the middle.
        try testing.expect(h.bar.press(&h.t, h.at(100)));
        try testing.expectEqual(@as(?f32, 100), h.bar.grab);

        // Pointer 30 further down: the thumb follows by 30, which on a travel of
        // 130 and a range of 260 is 60 of content.
        const moved = try h.bar.drag(&h.t, h.at(130));
        _ = h.t.flush();
        try testing.expectApproxEqAbs(@as(f32, 60), moved, 0.001);
        try testing.expectApproxEqAbs(@as(f32, 60), h.offset(), 0.001);
        // And the point that was grabbed is still under the pointer.
        try testing.expectApproxEqAbs(@as(f32, 30), h.bar.metrics(&h.t).pos, 0.001);

        // Dragged far past the end, the box stops at its end and says how much
        // of the drag it could use.
        _ = try h.bar.drag(&h.t, h.at(10_000));
        _ = h.t.flush();
        try testing.expectApproxEqAbs(@as(f32, 260), h.offset(), 0.001);

        h.bar.release();
        try testing.expect(!h.bar.dragging());
        // Let go, a pointer that keeps moving scrolls nothing.
        try testing.expectEqual(@as(f32, 0), try h.bar.drag(&h.t, h.at(0)));
        try testing.expectApproxEqAbs(@as(f32, 260), h.offset(), 0.001);
    }
}

test "a press on the groove pages the box, on whichever axis the bar is" {
    // `pageFrom` answers the number and four tests already read it; nothing
    // called `page`, which is the one that moves the box. Breaking its
    // horizontal arm passed the whole suite until this existed.
    for ([_]Axis{ .vertical, .horizontal }) |axis| {
        var h: Harness = undefined;
        try h.init(axis, 20, 26, .{ .padding = 0, .min_thumb = 0 });
        defer h.deinit();
        h.layout(200, 260);
        _ = h.t.flush();

        // Past the far end of the thumb: one viewport towards the pointer,
        // and the box has really moved rather than only been asked to.
        try testing.expectEqual(@as(f32, 260), try h.bar.page(&h.t, h.at(200)));
        _ = h.t.flush();
        try testing.expectEqual(@as(f32, 260), h.offset());

        // That put the thumb under the pointer, so a second press there is
        // on the thumb and pages nothing -- and the end of the content is
        // also where a bar that kept paging would run past.
        try testing.expectEqual(@as(f32, 0), try h.bar.page(&h.t, h.at(200)));
        _ = h.t.flush();
        try testing.expectEqual(@as(f32, 260), h.offset());

        // And back, which is the arm that moves the offset the other way.
        try testing.expectEqual(@as(f32, -260), try h.bar.page(&h.t, h.at(0)));
        _ = h.t.flush();
        try testing.expectEqual(@as(f32, 0), h.offset());
    }
}

test "a press misses the thumb, and on content that fits it grabs nothing" {
    // Both directions, through the same assertions: the arithmetic is
    // one coordinate's and the harness is built transposed, so a
    // horizontal bar is not a weaker copy of this test but this test.
    for ([_]Axis{ .vertical, .horizontal }) |axis| {
        var h: Harness = undefined;
        try h.init(axis, 20, 26, .{ .padding = 0, .min_thumb = 0 });
        defer h.deinit();
        h.layout(200, 260);
        _ = h.t.flush();

        // The thumb is the top half, so the bottom half is groove.
        try testing.expect(!h.bar.press(&h.t, h.at(200)));
        try testing.expectEqual(@as(?f32, null), h.bar.grab);
        try testing.expectEqual(@as(f32, 260), h.bar.pageFrom(&h.t, h.at(200)));
        try testing.expectEqual(@as(f32, 0), h.bar.pageFrom(&h.t, h.at(60)));

        // Tall enough for all of it: nothing to grab and nothing to page.
        h.layout(200, 600);
        try testing.expect(!h.bar.metrics(&h.t).needed());
        try testing.expect(!h.bar.press(&h.t, h.at(100)));
        try testing.expectEqual(@as(f32, 0), h.bar.pageFrom(&h.t, h.at(100)));
    }
}

test "a frame that scrolled nothing writes nothing" {
    // Both directions, through the same assertions: the arithmetic is
    // one coordinate's and the harness is built transposed, so a
    // horizontal bar is not a weaker copy of this test but this test.
    for ([_]Axis{ .vertical, .horizontal }) |axis| {
        var h: Harness = undefined;
        try h.init(axis, 20, 26, .{});
        defer h.deinit();
        h.layout(200, 260);
        _ = h.t.flush();

        // Sizing and moving the thumb are layout inputs, unlike the check box's
        // mark, so the first refresh really does cost a reposition.
        try testing.expect(try h.bar.refresh(&h.t));
        try testing.expect(h.t.flush().total() > 0);

        // Asked again with nothing changed: no write, and so no layout.
        try testing.expect(!try h.bar.refresh(&h.t));
        try testing.expectEqual(@as(u32, 0), h.t.flush().total());

        // A hover is a colour and still only one write.
        h.bar.setHovered(true);
        try testing.expect(try h.bar.refresh(&h.t));
        try testing.expect(!try h.bar.refresh(&h.t));
        try testing.expectEqual(h.bar.look.thumb_hovered, h.t.paint(h.bar.thumb).background);
        h.bar.grab = 4;
        try testing.expect(try h.bar.refresh(&h.t));
        try testing.expectEqual(h.bar.look.thumb_dragged, h.t.paint(h.bar.thumb).background);
    }
}

test "a horizontal bar is the same arithmetic on the other coordinate" {
    var t = try Tree.init(testing.allocator);
    defer t.deinit();
    try t.setStyle(t.root(), .{ .axis = .col, .align_items = .stretch });
    const col = try t.appendChild(t.root(), .{
        .axis = .col,
        .width = .{ .grow = 1 },
        .align_items = .stretch,
    });
    const box = try t.appendChild(col, .{ .axis = .row, .width = .{ .grow = 1 }, .height = .{ .fixed = 50 } });
    t.setPaint(box, .{ .clip_children = true });
    for (0..10) |_| {
        _ = try t.appendChild(box, .{ .width = .{ .fixed = 40 }, .flex_shrink = 0 });
    }
    var bar = try ScrollBar.init(&t, null, col, box, .horizontal, "", .{ .padding = 0, .min_thumb = 0 }, .{});
    t.layout(.{ .w = 200, .h = 200 });
    _ = t.flush();

    // 400 of content in a 200-wide box.
    const m = bar.metrics(&t);
    try testing.expectEqual(@as(f32, 200), m.track);
    try testing.expectEqual(@as(f32, 100), m.thumb);
    try testing.expectEqual(@as(f32, 200), m.range);

    _ = try bar.refresh(&t);
    t.layout(.{ .w = 200, .h = 200 });
    _ = t.flush();
    try testing.expectEqual(@as(f32, 100), t.bounds(bar.thumb).w);

    const b = t.bounds(bar.track);
    try testing.expect(bar.press(&t, .{ .x = b.x + 20, .y = b.y + b.h / 2 }));
    _ = try bar.drag(&t, .{ .x = b.x + 70, .y = b.y + b.h / 2 });
    _ = t.flush();
    try testing.expectApproxEqAbs(@as(f32, 100), t.style(box).scroll_x, 0.001);
    try testing.expectEqual(@as(f32, 0), t.style(box).scroll_y);
}
