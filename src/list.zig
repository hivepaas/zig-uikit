//! A list: rows that are one thing, and at most one of them current.
//!
//! The sixth widget, and the first one written because a **measurement**
//! asked for it rather than because an interface needed another control. A
//! list was hand-rolled twice in the demo -- a sidebar of places and a list
//! of files -- and the second time it was wrong in a way nothing on screen
//! could show: the `list` role sat on the sidebar's own box, which also held
//! a heading and a radio group, so Orca read "Điều hướng, List with 9 items"
//! before saying anything about a radio button three nodes away, and the
//! nine it counted was eleven children of which nine happened to be rows.
//!
//! ## What it owns
//!
//! The container, the rows, and the fact that those are the *only* children
//! of the container. That last one is the whole reason this exists. Orca
//! names an ancestor list and says its size every time it reads anything
//! inside one -- `speech_generator.py`'s `present_once` is
//! `[BLOCK_QUOTE, LIST]` -- and unlike a panel a list has no way out of it:
//! `is_layout_only` excuses an unnamed panel with the reason "lacks name,
//! description, and relations", and excuses no list at all. So a `list` whose
//! children are not its items is a lie about both the list and its size, and
//! the only durable fix is that the box carrying the role belongs to
//! something that cannot put anything else in it.
//!
//! `init` makes its own box. The caller hands it a parent and gets back rows
//! to fill, which is the opposite of how the demo had it.
//!
//! ## What it does not own
//!
//! What is *in* a row. The sidebar's rows are a swatch and a caption; the
//! file list's are a dot, a name, a size and a date in a column of its own.
//! A widget that owned both would be a layout engine with a list's name on
//! it, so each row is an element the caller fills. What the caller cannot do
//! is add a tenth child to the list that is not a row.
//!
//! ## Selection is a choice of shape, not a flag
//!
//! `Selection.none` is a list of things; `.one` is a list you pick from.
//! They are a union and not a `bool` plus an index because getting it wrong
//! is not a cosmetic error: twenty file rows reporting `selectable` would
//! have a screen reader say "not selected" twenty times about a list that has
//! no current item, which is a sentence that is both true and useless. The
//! demo had this right by hand and the type now makes the other way hard.
//!
//! ## The keyboard, and the shape it borrows
//!
//! A `.one` list is **one** Tab stop with the arrows inside it, which is the
//! radio group's shape and for the radio group's reason: nine places to go
//! are not nine Tabs to get past. `access.isOneOfAGroup` says so for
//! `list_item` now, Tab arrives at the row that is selected, and an arrow
//! moves focus and takes the selection with it -- which is what every desktop
//! list does, and which is why there is no separate "press" on a row: a Space
//! that selected would be a second owner of the selection the arrows already
//! move.
//!
//! A `.none` list is not focusable at all. Its rows have nothing to pick, so
//! there is nothing for an arrow to do and twenty of them would be twenty
//! stops. The two halves are one rule: focusable exactly where selectable.
//!
//! ## The pointer, which chooses on the press
//!
//! A click selects the row under it, and the *press* does it rather than the
//! release: `focus.choosesOnPress`. A row is not pressable, so `focus.Press`
//! arms nothing on it, and before that function existed a click moved focus
//! to a row and left the selection where it was -- which in a list is not a
//! small discrepancy, because the group's one Tab stop *is* the selection,
//! so tabbing out and back threw the clicked row away.
//!
//! Hover follows the same rule as focus: **lit exactly where pickable**. A
//! `.none` list lights nothing, since a row a click cannot choose has no
//! business looking like it is about to be chosen. `contains` is the
//! question a window asks before tinting what is under the pointer, and it
//! is not `indexOf`: the gap between two rows is this widget's paint too.
//!
//! Selection beats hover. `control.fillFor` on its own does not do that --
//! it folds selection into *resting* and puts hover above resting -- so
//! `rowPaintFor` passes the selected colour as the hovered one. A press
//! still beats both.
//!
//! What the pointer does **not** do: arm a row. Nothing sets that bit, and
//! `Look.row_armed` is painted only for a caller that tracks a press itself.
//! Nor a drag across rows, a rubber band, a Shift-click range or a
//! Control-click toggle: `Selection` is `one` or `none`, and a range is a
//! third shape in that union rather than a flag on this one.
//!
//! It allocates nothing: `init` takes the caller's storage for the rows.

const std = @import("std");

const access = @import("access.zig");
const control = @import("control.zig");
const paint = @import("paint.zig");
const style_mod = @import("style.zig");
const tree_mod = @import("tree.zig");

const Color = paint.Color;
const Index = tree_mod.Index;
const NodeId = access.NodeId;
const Paint = paint.Paint;
const Sizing = style_mod.Sizing;
const Style = style_mod.Style;
const Tree = tree_mod.Tree;

pub const State = control.State;

pub const Look = struct {
    /// A row's height, and the inset and gap *inside* it. The row is the
    /// list's; what goes in it is the caller's, and these are the numbers
    /// the two have to agree on.
    row_height: f32 = 28,
    padding: f32 = 7,
    gap: f32 = 8,
    /// Between rows.
    spacing: f32 = 4,
    corner_radius: f32 = 6,
    /// A row's width. `.content` leaves it to the container, which is what a
    /// sidebar wants; a file list whose rows are wider than its box sets it
    /// and is the reason a horizontal scroll bar has anything to do.
    row_width: Sizing = .content,

    row: Color = Color.transparent,
    /// Every other row, if a list wants them striped. The alternate is the
    /// *resting* colour of those rows and nothing else: selection, hover and
    /// a press all still win over it, which is why it is here and not a flag
    /// the caller paints by hand.
    row_alt: ?Color = null,
    row_hovered: Color = Color.hex(0x2A2D33),
    row_armed: Color = Color.hex(0x3A62C0),
    row_selected: Color = Color.hex(0x4C7EF3),
    row_disabled: Color = Color.transparent,
};

/// Which row is current, and whether that is a question this list answers.
pub const Selection = union(enum) {
    /// No row is current and none can be. Rows do not report `selectable`,
    /// so a screen reader says nothing about selection -- which is the truth
    /// about a list of files with no current file.
    none,
    /// Rows report `selectable`, and this is the current one. `null` is a
    /// list you pick from that nothing has been picked from yet, which is a
    /// state AT-SPI can say and this allows; `radio.zig` deliberately does
    /// not, because the platforms disagree on what Tab then does and a radio
    /// group always has a choice.
    one: ?usize,
};

/// One row. Built and painted by the list; filled by the caller.
pub const Item = struct {
    /// Append the row's contents here.
    box: Index = tree_mod.none,
    node: NodeId = access.no_node,
    state: State = .{},
    selected: bool = false,
    /// Its position among the rows, which is what the stripe is worked out
    /// from. Kept so that a row can repaint without the list.
    index: usize = 0,
    applied: ?Applied = null,

    const Applied = struct {
        state: State,
        selected: bool,

        fn eql(a: Applied, b: Applied) bool {
            return a.state.eql(b.state) and a.selected == b.selected;
        }
    };

    /// Whether `el` is this row's or something in it -- and painted with it.
    /// Not a popover anchored to the row, which is the row's child by the
    /// tree and over the top of everything on screen: see
    /// `Tree.isWithinSameLayer`, which this cost a CI failure to learn.
    pub fn contains(self: Item, t: *const Tree, el: Index) bool {
        return el != tree_mod.none and t.isWithinSameLayer(el, self.box);
    }

    /// Writes this row's paint if what it is computed from has changed, and
    /// says whether it did.
    pub fn refresh(self: *Item, t: *Tree, look: Look) bool {
        const want: Applied = .{ .state = self.state, .selected = self.selected };
        if (self.applied) |a| if (a.eql(want)) return false;
        t.setPaint(self.box, rowPaintFor(look, self.state, self.selected, self.index));
        self.applied = want;
        return true;
    }
};

/// A row's paint. Selection beats the stripe, and the four interaction bits
/// beat both -- `control.fillFor`'s order, shared with every other widget so
/// that two disabled things in one window cannot be painted by two rules.
pub fn rowPaintFor(look: Look, st: State, selected: bool, index: usize) Paint {
    const resting = if (selected)
        look.row_selected
    else if (look.row_alt) |alt|
        (if (index % 2 == 0) alt else look.row)
    else
        look.row;
    return .{
        .background = control.fillFor(.{
            .resting = resting,
            // Selection beats hover, which `fillFor` on its own does not do:
            // it folds selection into *resting*, and hover sits above
            // resting, so the pointer used to wipe the selection colour off
            // the row that was selected. Measured by a test written to check
            // the opposite. A press still beats both, because a press on the
            // selected row is the one gesture that has something to say
            // about it.
            .hovered = if (selected) look.row_selected else look.row_hovered,
            .armed = look.row_armed,
            .disabled = look.row_disabled,
        }, st),
        .corner_radius = look.corner_radius,
    };
}

/// The rows, the role, and the rule that the one holds only the other.
pub const List = struct {
    /// The container, and the node a screen reader is told about. Made by
    /// `init`, never handed in: a box the caller owns is a box the caller can
    /// put a heading in, which is the bug this widget was written for.
    box: Index,
    node: NodeId,
    items: []Item,
    look: Look,
    selection: Selection,

    /// `items` is the caller's storage, one per name, and must outlive the
    /// list. Nothing here allocates.
    pub fn init(
        t: *Tree,
        at: ?*access.Tree,
        parent: Index,
        name: []const u8,
        items: []Item,
        names: []const []const u8,
        selection: Selection,
        look: Look,
        style: Style,
    ) !List {
        std.debug.assert(items.len == names.len);
        switch (selection) {
            .none => {},
            .one => |i| if (i) |at_i| std.debug.assert(at_i < items.len),
        }
        var self: List = .{
            .box = parent,
            .node = access.no_node,
            .items = items,
            .look = look,
            .selection = selection,
        };
        try self.attach(t, at, parent, name, names, style);
        return self;
    }

    pub fn attach(
        self: *List,
        t: *Tree,
        at: ?*access.Tree,
        parent: Index,
        name: []const u8,
        names: []const []const u8,
        style: Style,
    ) !void {
        var frame = style;
        frame.axis = .col;
        frame.gap = self.look.spacing;
        self.box = try t.appendChild(parent, frame);

        // Registered before the rows, so that they are its children: a
        // node's parent is its nearest registered ancestor, which is what
        // makes registration order the tree's shape.
        self.node = if (at) |a| try a.add(t, self.box, .{
            .role = .list,
            .name = name,
        }) else access.no_node;

        const selectable = self.selection != .none;
        const chosen = self.current();
        for (self.items, names, 0..) |*it, item_name, i| {
            it.* = .{ .index = i, .selected = chosen != null and chosen.? == i };

            var row = Style{};
            row.axis = .row;
            row.width = self.look.row_width;
            row.height = .{ .fixed = self.look.row_height };
            row.align_items = .center;
            row.gap = self.look.gap;
            row.padding = self.look.padding;
            row.flex_shrink = 0;
            it.box = try t.appendChild(self.box, row);
            t.setPaint(it.box, rowPaintFor(self.look, it.state, it.selected, i));

            // The row is the name, not the labels in it. Whatever the caller
            // puts inside stays a node of its own underneath -- as a GTK
            // row's cells do -- so flat review can still reach either half.
            it.node = if (at) |a| try a.add(t, it.box, .{
                .role = .list_item,
                .name = item_name,
                // Focusable exactly when there is a selection for the arrows
                // to move. A list you pick from is a list you have to be able
                // to reach to pick from; a list of things has nothing for the
                // keyboard to do in it, and twenty file rows that each took
                // focus would be twenty Tab stops to get past -- which is
                // what `isOneOfAGroup` stops being true of them for, and this
                // is the other half of the same sentence.
                .state = .{
                    .focusable = selectable and !it.state.disabled,
                    .selectable = selectable,
                    .selected = it.selected,
                },
            }) else access.no_node;

            it.applied = .{ .state = it.state, .selected = it.selected };
        }
    }

    /// The row `el` is in, or null.
    pub fn indexOf(self: List, t: *const Tree, el: Index) ?usize {
        for (self.items, 0..) |it, i| if (it.contains(t, el)) return i;
        return null;
    }

    /// The row carrying `node`, or null.
    pub fn indexOfNode(self: List, node: NodeId) ?usize {
        if (node == access.no_node) return null;
        for (self.items, 0..) |it, i| if (it.node == node) return i;
        return null;
    }

    /// The current row, or null -- including for a list that has no notion
    /// of one.
    pub fn current(self: List) ?usize {
        return switch (self.selection) {
            .none => null,
            .one => |i| i,
        };
    }

    /// Whether `el` is this list's box or anything inside it -- a row, what a
    /// caller put in a row, or the background between two rows.
    ///
    /// Not the same question as `indexOf`, and the difference matters to a
    /// window that tints whatever is under the pointer unless a widget says
    /// it owns the paint there: the gap between two rows is the list's, and a
    /// generic highlight on it would be a second owner of a colour this
    /// widget decides.
    ///
    /// `isWithinSameLayer` and not `isWithin`, for a reason that cost a CI
    /// failure: a popover anchored to a row is that row's child in the tree
    /// and is painted over everything, so a list claiming it would take the
    /// window's highlight off a popover it does not draw.
    pub fn contains(self: List, t: *const Tree, el: Index) bool {
        return el != tree_mod.none and t.isWithinSameLayer(el, self.box);
    }

    /// Lights the row under the pointer, and unlights the rest.
    ///
    /// A `.none` list lights nothing, which is the same rule as `focusable`
    /// and for the same reason: *lit exactly where pickable*. A row that a
    /// click cannot choose and an arrow cannot reach has no business looking
    /// like it is about to be chosen, and twenty file rows that lit under the
    /// pointer would promise twenty times that something would happen.
    pub fn setHovered(self: *List, t: *const Tree, el: Index) void {
        const on = if (self.selection == .none) null else self.indexOf(t, el);
        // Every row is told, not just the one under the pointer: leaving one
        // is as much a change as arriving on another.
        for (self.items, 0..) |*it, i| it.state.hovered = (on != null and on.? == i);
    }

    pub fn refresh(self: *List, t: *Tree) bool {
        var wrote = false;
        for (self.items) |*it| wrote = it.refresh(t, self.look) or wrote;
        return wrote;
    }

    /// Makes row `i` the current one -- or none, with `null` -- and returns
    /// the accessibility states the two rows had, the one that lost it first
    /// and the one that gained it, for a bridge to turn into signals.
    ///
    /// Selecting the one already selected moves nothing and says so by
    /// returning the states they still have; a bridge sends nothing for an
    /// empty difference, so the caller needs no check. Asserts on a list
    /// whose selection is `.none`: there is no current row to move.
    pub fn select(self: *List, t: *Tree, at: ?*access.Tree, i: ?usize) [2]Moved {
        std.debug.assert(self.selection != .none);
        if (i) |to| std.debug.assert(to < self.items.len);
        const was = self.current();
        var out: [2]Moved = .{
            .{ .node = self.nodeAt(was), .state = self.stateOf(was) },
            .{ .node = self.nodeAt(i), .state = self.stateOf(i) },
        };
        if (sameRow(was, i)) return out;

        if (was) |from| self.items[from].selected = false;
        if (i) |to| self.items[to].selected = true;
        self.selection = .{ .one = i };
        _ = self.refresh(t);
        if (at) |a| {
            if (self.nodeAt(was) != access.no_node)
                out[0].state = a.setState(self.nodeAt(was), self.stateOf(was));
            if (self.nodeAt(i) != access.no_node)
                out[1].state = a.setState(self.nodeAt(i), self.stateOf(i));
        }
        return out;
    }

    fn sameRow(a: ?usize, b: ?usize) bool {
        if (a == null and b == null) return true;
        if (a == null or b == null) return false;
        return a.? == b.?;
    }

    fn nodeAt(self: List, i: ?usize) NodeId {
        const row = i orelse return access.no_node;
        return self.items[row].node;
    }

    /// Every bit of a row's accessibility state, not the ones that changed:
    /// `access.Tree.setState` replaces the set, so a `stateOf` that left
    /// `focusable` out would un-focus the row as a side effect of selecting
    /// it -- and the tree drops its focus when the focused node stops being
    /// focusable, so the next arrow would have had nowhere to come from.
    fn stateOf(self: List, i: ?usize) access.State {
        const row = i orelse return .{};
        const it = self.items[row];
        const selectable = self.selection != .none;
        return .{
            .focusable = selectable and !it.state.disabled,
            .selectable = selectable,
            .selected = it.selected,
            .disabled = it.state.disabled,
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
    items: [4]Item,
    l: List,

    const names = [_][]const u8{ "một", "hai", "ba", "bốn" };

    fn init(self: *Harness, selection: Selection, look: Look) !void {
        self.t = try Tree.init(testing.allocator);
        errdefer self.t.deinit();
        self.at = try access.Tree.init(testing.allocator, "w");
        errdefer self.at.deinit();
        self.items = .{ .{}, .{}, .{}, .{} };
        self.l = try List.init(
            &self.t,
            &self.at,
            self.t.root(),
            "Danh sách",
            &self.items,
            &names,
            selection,
            look,
            .{},
        );
        self.t.layout(.{ .w = 300, .h = 400 });
        _ = self.t.flush();
    }

    fn deinit(self: *Harness) void {
        self.at.deinit();
        self.t.deinit();
    }
};

test "the list holds its rows and nothing else" {
    var h: Harness = undefined;
    try h.init(.{ .one = 1 }, .{});
    defer h.deinit();

    // The one invariant this widget exists for, asserted the way Orca walks
    // it: from the list node down, every child is an item.
    try testing.expectEqual(access.Role.list, h.at.get(h.l.node).?.role);
    const children = h.at.children(h.l.node);
    try testing.expectEqual(@as(usize, 4), children.len);
    for (children, h.l.items) |child, it| {
        try testing.expectEqual(it.node, child);
        try testing.expectEqual(access.Role.list_item, h.at.get(child).?.role);
    }

    // And the box carrying the role is the widget's own, not the parent it
    // was given: a caller cannot reach it to put a heading in.
    try testing.expect(h.l.box != h.t.root());
    try testing.expectEqual(h.l.box, h.at.get(h.l.node).?.element);
}

test "a list you pick from says so on every row, and a list of things says nothing" {
    var picked: Harness = undefined;
    try picked.init(.{ .one = 2 }, .{});
    defer picked.deinit();
    for (picked.l.items, 0..) |it, i| {
        const st = picked.at.get(it.node).?.state;
        try testing.expect(st.selectable);
        try testing.expectEqual(i == 2, st.selected);
    }

    // The twenty-rows-saying-"not selected" case, which is what the union is
    // for: nothing on these rows mentions selection at all.
    var things: Harness = undefined;
    try things.init(.none, .{});
    defer things.deinit();
    for (things.l.items) |it| {
        const st = things.at.get(it.node).?.state;
        try testing.expect(!st.selectable);
        try testing.expect(!st.selected);
    }
    try testing.expectEqual(@as(?usize, null), things.l.current());
}

test "selecting moves two rows, and reselecting moves none" {
    var h: Harness = undefined;
    try h.init(.{ .one = 0 }, .{});
    defer h.deinit();

    const moved = h.l.select(&h.t, &h.at, 3);
    // The one that lost it first, then the one that gained it, each with the
    // state it had before -- which is what a bridge diffs against.
    try testing.expectEqual(h.l.items[0].node, moved[0].node);
    try testing.expect(moved[0].state.selected);
    try testing.expectEqual(h.l.items[3].node, moved[1].node);
    try testing.expect(!moved[1].state.selected);

    try testing.expect(!h.at.get(h.l.items[0].node).?.state.selected);
    try testing.expect(h.at.get(h.l.items[3].node).?.state.selected);
    try testing.expectEqual(@as(?usize, 3), h.l.current());

    // Again, on the one that already has it: both differences are empty, so
    // a bridge sends nothing without being told to check.
    const again = h.l.select(&h.t, &h.at, 3);
    for (again) |m| try testing.expectEqual(
        @as(u8, @bitCast(h.at.get(m.node).?.state)),
        @as(u8, @bitCast(m.state)),
    );

    // And off, which is a state `.one` allows.
    const off = h.l.select(&h.t, &h.at, null);
    try testing.expectEqual(h.l.items[3].node, off[0].node);
    try testing.expect(off[0].state.selected);
    try testing.expectEqual(access.no_node, off[1].node);
    try testing.expect(!h.at.get(h.l.items[3].node).?.state.selected);
    try testing.expectEqual(@as(?usize, null), h.l.current());
}

test "selection beats the stripe, and a press beats both" {
    const look: Look = .{ .row_alt = Color.hex(0x202020), .row = Color.hex(0x101010) };
    var h: Harness = undefined;
    try h.init(.{ .one = 1 }, look);
    defer h.deinit();

    // Rows 0 and 2 are striped, row 3 is not, and row 1 is selected -- which
    // is also an even row, so a version that painted the stripe last would
    // pass every other assertion here.
    try testing.expectEqual(look.row_alt.?, h.t.paint(h.l.items[0].box).background);
    try testing.expectEqual(look.row_selected, h.t.paint(h.l.items[1].box).background);
    try testing.expectEqual(look.row_alt.?, h.t.paint(h.l.items[2].box).background);
    try testing.expectEqual(look.row, h.t.paint(h.l.items[3].box).background);

    // A row repaints from nothing but itself -- `refresh` is not passed its
    // position -- so each row has to know where it is. Row 3 is the one that
    // says so: an unstriped row that a list which forgot the index would
    // paint striped.
    h.l.items[3].applied = null;
    try testing.expect(h.l.refresh(&h.t));
    try testing.expectEqual(look.row, h.t.paint(h.l.items[3].box).background);

    h.l.items[1].state.armed = true;
    try testing.expect(h.l.refresh(&h.t));
    try testing.expectEqual(look.row_armed, h.t.paint(h.l.items[1].box).background);
    // Nothing else moved, and a second refresh writes nothing: the paint is
    // computed from the two bits above and cached on each row.
    try testing.expectEqual(look.row_alt.?, h.t.paint(h.l.items[0].box).background);
    try testing.expect(!h.l.refresh(&h.t));
}

test "a row's geometry is the list's, and what is in it is the caller's" {
    var h: Harness = undefined;
    try h.init(.none, .{ .row_height = 30, .spacing = 6, .padding = 5, .gap = 4 });
    defer h.deinit();

    const first = h.t.bounds(h.l.items[0].box);
    const second = h.t.bounds(h.l.items[1].box);
    try testing.expectEqual(@as(f32, 30), first.h);
    try testing.expectEqual(first.y + 30 + 6, second.y);

    // A cell the caller appends sits inside the padding, and the list never
    // looks at it again.
    const cell = try h.t.appendChild(h.l.items[0].box, .{
        .width = .{ .fixed = 10 },
        .height = .{ .fixed = 10 },
    });
    h.t.layout(.{ .w = 300, .h = 400 });
    _ = h.t.flush();
    try testing.expectEqual(first.x + 5, h.t.bounds(cell).x);
    try testing.expectEqual(@as(usize, 0), h.l.indexOf(&h.t, cell).?);
    // Still four rows, and the accessibility tree still has four children:
    // the cell is not a node, so it is not an item.
    try testing.expectEqual(@as(usize, 4), h.at.children(h.l.node).len);
}

test "a list you pick from is one Tab stop, at the row that is selected" {
    var h: Harness = undefined;
    try h.init(.{ .one = 2 }, .{});
    defer h.deinit();

    // One stop for four rows, and it is the selected one: the radio group's
    // shape, for the radio group's reason.
    var stops: usize = 0;
    var at_row: ?NodeId = null;
    var from = access.no_node;
    while (focus.next(&h.at, from, false, .{})) |stop| {
        if (at_row != null and stop == at_row.?) break;
        if (at_row == null) at_row = stop;
        stops += 1;
        from = stop;
        if (stops > 8) break;
    }
    try testing.expectEqual(@as(usize, 1), stops);
    try testing.expectEqual(h.l.items[2].node, at_row.?);

    // Moving the selection moves the stop with it, because the stop *is* the
    // selection: a list Tab left on its third row is a list Tab comes back
    // to on its third row.
    _ = h.l.select(&h.t, &h.at, 0);
    try testing.expectEqual(h.l.items[0].node, focus.next(&h.at, access.no_node, false, .{}).?);
}

test "a list of things is not in the Tab order at all" {
    var h: Harness = undefined;
    try h.init(.none, .{});
    defer h.deinit();

    // Not one stop, not four: none. Twenty file rows that each took focus
    // would be twenty Tabs to get past, and there is nothing in them to pick.
    try testing.expectEqual(@as(?NodeId, null), focus.next(&h.at, access.no_node, false, .{}));
    for (h.l.items) |it| try testing.expect(!h.at.get(it.node).?.state.focusable);
}

test "an arrow moves inside the list, and selecting keeps the row focusable" {
    var h: Harness = undefined;
    try h.init(.{ .one = 1 }, .{});
    defer h.deinit();

    const second = h.l.items[1].node;
    const third = focus.arrow(&h.at, second, false).?;
    try testing.expectEqual(h.l.items[2].node, third);
    // The arrow moves focus; what it *means* is the caller's, as it is for
    // the radio group -- so the selection only follows because this asks it
    // to.
    _ = h.l.select(&h.t, &h.at, h.l.indexOfNode(third).?);
    try testing.expectEqual(@as(?usize, 2), h.l.current());

    // And the row it moved to is still focusable after being selected, which
    // is the whole reason `stateOf` writes every bit and not the ones that
    // changed: `setState` replaces the set, and a tree whose focused node
    // stops being focusable drops its focus.
    try testing.expect(h.at.get(third).?.state.focusable);
    h.at.setFocus(third);
    _ = h.l.select(&h.t, &h.at, 3);
    try testing.expect(h.at.get(third).?.state.focusable);
    try testing.expectEqual(third, h.at.focus);

    // Up from the first wraps to the last, which is `focus.arrow`'s rule and
    // not this widget's -- checked here because a list is the first thing to
    // meet it with more than three members.
    try testing.expectEqual(h.l.items[3].node, focus.arrow(&h.at, h.l.items[0].node, true).?);
}

test "a press chooses the row under the pointer, and the Tab stop comes with it" {
    var h: Harness = undefined;
    try h.init(.{ .one = 0 }, .{});
    defer h.deinit();

    // What this measured before `focus.choosesOnPress` existed: pressing the
    // fourth row focused it, left the selection on the first, and left the
    // list's one Tab stop on the first -- so tabbing out and back threw away
    // the row the user had clicked. Focus and selection in a list are one
    // thing, and a press has to move both.
    const row3 = h.l.items[3].node;
    const chosen = focus.choosesOnPress(&h.at, row3).?;
    try testing.expectEqual(row3, chosen);
    _ = h.l.select(&h.t, &h.at, h.l.indexOfNode(chosen).?);

    try testing.expectEqual(@as(?usize, 3), h.l.current());
    try testing.expectEqual(row3, focus.next(&h.at, access.no_node, false, .{}).?);
    // And the row that lost it is still a row a Tab can reach *through* the
    // group, which is what `stateOf` writing every bit is for.
    try testing.expect(h.at.get(h.l.items[0].node).?.state.focusable);
    try testing.expect(!h.at.get(h.l.items[0].node).?.state.selected);
}

test "the pointer lights the row it is on, and nothing in a list you cannot pick" {
    var h: Harness = undefined;
    try h.init(.{ .one = 0 }, .{});
    defer h.deinit();

    h.l.setHovered(&h.t, h.l.items[2].box);
    for (h.l.items, 0..) |it, i| try testing.expectEqual(i == 2, it.state.hovered);
    // `setHovered` moves the bits and `refresh` writes the paint, which is
    // the shape every other widget here has: a caller that forgets the
    // second call changes nothing on screen.
    _ = h.l.refresh(&h.t);
    try testing.expectEqual(h.l.look.row_hovered, h.t.paint(h.l.items[2].box).background);

    // Leaving one is as much a change as arriving on another: a pointer that
    // has left the list lights nothing, and a version that returned on the
    // first hit would leave the old row lit.
    h.l.setHovered(&h.t, tree_mod.none);
    for (h.l.items) |it| try testing.expect(!it.state.hovered);

    // Selection wins over hover on the row that has both, and a press still
    // wins over selection. The first of those three was wrong until this
    // test asked: `fillFor` puts hover above resting and `rowPaintFor` folds
    // selection into resting, so pointing at the selected row un-coloured it.
    h.l.setHovered(&h.t, h.l.items[0].box);
    _ = h.l.refresh(&h.t);
    try testing.expectEqual(h.l.look.row_selected, h.t.paint(h.l.items[0].box).background);
    h.l.items[0].state.armed = true;
    _ = h.l.refresh(&h.t);
    try testing.expectEqual(h.l.look.row_armed, h.t.paint(h.l.items[0].box).background);
}

test "a list of things lights no row, because a pointer cannot pick one either" {
    var h: Harness = undefined;
    try h.init(.none, .{});
    defer h.deinit();

    // Lit exactly where pickable: the same rule as focusable, and for the
    // same reason. Twenty file rows lighting under the pointer would promise
    // twenty times that something was about to happen.
    h.l.setHovered(&h.t, h.l.items[1].box);
    for (h.l.items) |it| try testing.expect(!it.state.hovered);
    try testing.expectEqual(@as(?NodeId, null), focus.choosesOnPress(&h.at, h.l.items[1].node));
}

test "the list owns the paint between its rows, not just on them" {
    var h: Harness = undefined;
    try h.init(.{ .one = 0 }, .{});
    defer h.deinit();

    // `indexOf` answers "which row"; `contains` answers "is this mine at
    // all". A window that tints whatever is under the pointer unless a
    // widget claims it needs the second question: the gap between two rows
    // is the list's, and `indexOf` says null there.
    try testing.expect(h.l.contains(&h.t, h.l.box));
    try testing.expect(h.l.contains(&h.t, h.l.items[2].box));
    try testing.expectEqual(@as(?usize, null), h.l.indexOf(&h.t, h.l.box));
    try testing.expect(!h.l.contains(&h.t, h.t.root()));
    try testing.expect(!h.l.contains(&h.t, tree_mod.none));
}

test "a popover anchored to a row is the row's child and none of the row's paint" {
    var h: Harness = undefined;
    try h.init(.{ .one = 0 }, .{});
    defer h.deinit();

    // What the demo does: the popover hangs off the selected row, out of
    // flow, in the popover layer. By the tree it is the row's child; on
    // screen it covers the sidebar and the list draws none of it.
    const pop = try h.t.appendChild(h.l.items[0].box, .{ .position = .absolute });
    h.t.setPaint(pop, .{ .layer = 64 });
    const inside_pop = try h.t.appendChild(pop, .{});
    h.t.layout(.{ .w = 300, .h = 400 });
    _ = h.t.flush();

    // The list does not own it, so the window's own highlight still applies
    // there. With `isWithin` in place of `isWithinSameLayer` all four of
    // these go the other way, and the Mac's cursor check says "the wrong
    // thing highlighted".
    try testing.expect(!h.l.contains(&h.t, pop));
    try testing.expect(!h.l.contains(&h.t, inside_pop));
    try testing.expectEqual(@as(?usize, null), h.l.indexOf(&h.t, pop));
    try testing.expectEqual(@as(?usize, null), h.l.indexOf(&h.t, inside_pop));

    // And the row underneath does not light up because the pointer is on the
    // popover over it.
    h.l.setHovered(&h.t, inside_pop);
    for (h.l.items) |it| try testing.expect(!it.state.hovered);

    // The row itself is still the row's, which is the half that must not
    // break while fixing the other.
    try testing.expect(h.l.contains(&h.t, h.l.items[0].box));
    try testing.expectEqual(@as(?usize, 0), h.l.indexOf(&h.t, h.l.items[0].box));
}
