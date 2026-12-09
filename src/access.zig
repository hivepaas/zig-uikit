//! The accessibility tree: what a screen reader is told the interface is.
//!
//! `docs/text-and-accessibility.md` §3 asks for "one internal accessibility
//! tree" feeding every platform, with the node shape spikes C and D both used:
//! role, name, bounds, state, text, parent, children, index in parent, and a
//! stable id. This is that tree. It links nothing, and the platform adapters
//! (`platform/macos.zig` today) read it.
//!
//! **It is not the layout tree, and that is the main decision here.** Layout
//! is full of elements that are not things: the demo's caret is three
//! elements -- an anchor, a spacer and a box -- because there is no absolute
//! positioning, and a row of cards has a container whose only job is the gap
//! between them. A screen reader that walked the layout tree would announce
//! every one. So accessible nodes are *registered* against the layout
//! elements that carry them, and the rest of the layout tree does not exist
//! here. A node's parent is the nearest registered ancestor in layout, which
//! is what keeps the two trees consistent without asking the caller to state
//! the structure twice.
//!
//! **Ids are stable and never reused.** VoiceOver, Narrator and Orca all
//! decide "same element or new one" by id; spike D's README records what
//! happens otherwise -- everything is announced as new. An id is the node's
//! slot, a removed node's slot is never handed out again, and asking about a
//! removed id answers null rather than describing whatever replaced it. That
//! is also this tree's half of §5's lifetime problem: an adapter's object can
//! outlive its node, and when it asks, the node is simply gone.
//!
//! **Bounds are not stored.** A node names its layout element and the bounds
//! are read from layout when asked, so a relayout cannot leave the
//! accessibility tree describing where things used to be.

const std = @import("std");
const Allocator = std.mem.Allocator;

const tree_mod = @import("tree.zig");
const document = @import("document.zig");
const geometry = @import("geometry.zig");

const LayoutTree = tree_mod.Tree;
const Index = tree_mod.Index;
const Document = document.Document;
const Rect = geometry.Rect;

pub const NodeId = u32;
pub const no_node: NodeId = std.math.maxInt(NodeId);

/// What a node is. Deliberately short: the platforms each have dozens and
/// they do not line up (UIA control types against AT-SPI roles against AppKit
/// role strings), so each adapter maps this list and nothing longer.
pub const Role = enum {
    /// The root: the window's content.
    window,
    /// A container with a name of its own -- a card, a panel -- that a screen
    /// reader can enter and leave.
    group,
    /// Text that is read, not edited. Its name is the text.
    static_text,
    /// Editable text, backed by a `Document`.
    text_field,
    button,
    /// A two-state control whose state is `State.checked`. Pressed like a
    /// button and reported as a different role, which is the whole reason it
    /// is in this list: a screen reader says "check box, checked" and not
    /// "button".
    check_box,
    /// One choice out of several. Its state is `State.checked`, like a check
    /// box's, and what makes it a different role is that **choosing it
    /// unchooses its siblings** -- which is also why `focus.zig` treats a
    /// run of them as one Tab stop with arrows inside it.
    ///
    /// There is no radio *group* role here because AT-SPI has none: a group
    /// is a `panel` holding radio buttons, tied together by `member-of`
    /// relations, and `Atspi.Role` offers only `RADIO_BUTTON` and
    /// `RADIO_MENU_ITEM`. So a group is a `group`, and the relations are not
    /// implemented -- see `a11y.zig`.
    radio_button,
    /// A bar that says where a scrolled box is scrolled to, and moves it.
    ///
    /// The first role here with a **value** rather than a name or a bit, and
    /// it is a node only because of that: see `Node.value`. AT-SPI's
    /// `scroll bar` role with nothing behind it is worse than no node at all,
    /// announced and then silent when asked anything.
    scroll_bar,
    /// A scrolled view: the box and its bars, together.
    ///
    /// Not the box that clips -- the thing that *holds* the box and the bar,
    /// because that is where both of them are children of one node. Without
    /// it the bar's accessibility parent is whatever registered ancestor it
    /// happens to have, which is a bar that belongs to nothing.
    scroll_pane,
    /// A sequence of items a screen reader can count.
    ///
    /// The role exists for `list_item` to be inside: an item's position in
    /// its set is what makes "3 of 20" possible, and a set needs a
    /// container. **Not** `list_box`, which AT-SPI numbers separately (98)
    /// and which Orca treats differently -- see the README.
    list,
    /// One entry of a `list`. Its name is what the entry says, all of it:
    /// a row of three labels is one thing read once, not three things read
    /// in a row.
    list_item,
};

/// Whether a run of these, under one accessibility parent, is **one** Tab
/// stop with arrow keys inside it rather than one stop each.
///
/// Separate from `isPressable` because they are different questions that
/// happen to have the same answer for every role written so far: a check box
/// is pressed and is its own Tab stop, a radio button is pressed and is not.
/// Menu items and list rows would be the other way round.
pub fn isOneOfAGroup(r: Role) bool {
    return switch (r) {
        // Twenty rows of a file list are twenty Tab stops on no platform.
        // This was `false` while nothing took focus into a list, because a
        // role claiming to be one stop while being none is a Tab order that
        // disagrees with itself; `list.List` makes its rows focusable when
        // there is a selection for them to move, and that is what changed.
        .radio_button, .list_item => true,
        .window, .group, .static_text, .text_field, .button, .check_box, .scroll_bar, .scroll_pane, .list => false,
    };
}

/// Whether this node is the member of its group that a Tab arrives at.
///
/// Two states mean "this is the one", for two roles, and they are not
/// interchangeable: `checked` is a radio button's and `selected` is a list
/// row's. AT-SPI reports each only for the role it belongs to -- see
/// `statesOf` -- so asking for both here is asking one question, not
/// collapsing two. `selectable` is required with `selected` for the same
/// reason it is on the bus: a `selected` bit on a row of a list with no
/// current row is a bit nothing set.
pub fn isCurrentInGroup(n: Node) bool {
    return n.state.checked or (n.state.selectable and n.state.selected);
}

/// The roles that are pressed: armed on a press and fired on a release over
/// the same one.
///
/// This exists because `focus.zig` asked `role == .button` in four places,
/// each a different question -- does Tab stop here, does a click focus it,
/// does Space activate it, is this what a press armed -- and every one of
/// them meant "a control you press" rather than "a button". With one
/// pressable role the two were the same sentence. With two they are not.
pub fn isPressable(r: Role) bool {
    return switch (r) {
        .button, .check_box, .radio_button => true,
        // A scroll bar is dragged, not pressed, and `pointer.zig` owns that:
        // a press on the thumb takes hold of it rather than arming it.
        .window, .group, .static_text, .text_field, .scroll_bar, .scroll_pane, .list, .list_item => false,
    };
}

/// Walks the members of one node's group, in tree order, **including the
/// node itself**.
///
/// The group is the same rule `focus.zig` navigates by -- the nodes of one
/// role under one accessibility parent -- with the filter taken off, and that
/// difference is the point. Navigation skips a disabled member because an
/// arrow should not land on it; membership keeps it, because "2 of 3" has to
/// stay 3 when the middle choice is greyed out. The choice still exists; the
/// user just cannot take it.
///
/// Empty for a role that is not one of a group, and for a node with no
/// parent: there is no set to be a member of.
pub const GroupIter = struct {
    tree: *const Tree,
    siblings: []const NodeId,
    role: Role,
    i: usize = 0,

    pub fn next(self: *GroupIter) ?NodeId {
        while (self.i < self.siblings.len) {
            const c = self.siblings[self.i];
            self.i += 1;
            const n = self.tree.get(c) orelse continue;
            if (n.role == self.role) return c;
        }
        return null;
    }

    /// How many members there are. Walks a copy, so the iterator is not
    /// spent by asking.
    pub fn count(self: GroupIter) usize {
        var it = self;
        var n: usize = 0;
        while (it.next() != null) n += 1;
        return n;
    }
};

pub fn groupMembers(at: *const Tree, id: NodeId) GroupIter {
    const empty: GroupIter = .{ .tree = at, .siblings = &.{}, .role = .window };
    const n = at.get(id) orelse return empty;
    if (!isOneOfAGroup(n.role)) return empty;
    const p = at.parent(id) orelse return empty;
    return .{ .tree = at, .siblings = at.children(p), .role = n.role };
}

pub const State = packed struct(u8) {
    focusable: bool = false,
    editable: bool = false,
    disabled: bool = false,
    /// A `check_box`'s state. Meaningless on any other role, and `statesOf`
    /// reports it only for a role that can be checked, so a stray bit on a
    /// label cannot reach the bus.
    checked: bool = false,
    /// This is one of a set the user chooses from -- a row of a list that
    /// has a current item, rather than a row of a list that is just rows.
    ///
    /// Not derived from the role, deliberately. A list of files to read and
    /// a list of places to go are both `list_item`, and only the second has
    /// a selection; a screen reader told that every row of the first is
    /// *not selected* would say so on each of twenty rows, which is both
    /// noise and false.
    selectable: bool = false,
    /// And it is the one chosen. Reported only together with `selectable`,
    /// which is what makes the pair work the way `checkable`/`checked` does:
    /// one bit says the question exists, the other answers it.
    selected: bool = false,
    _rest: u2 = 0,
};

/// Where a node's value is read from, each variant naming a live source in
/// the layout tree rather than a number.
///
/// Nothing is copied, for the reason `doc` is borrowed and `bounds` are
/// asked of layout: a scroll offset that had been copied into this tree
/// would be a screen reader told where the list *was*. A scrolled box keeps
/// its position in `Style.scroll_x`/`scroll_y` -- see `scroll_bar.zig` on
/// why the bar owns nothing -- so the honest thing to store is which box.
pub const ValueSource = union(enum) {
    /// The vertical scroll offset of this element.
    scroll_y: Index,
    scroll_x: Index,

    pub fn element(self: ValueSource) Index {
        return switch (self) {
            inline else => |el| el,
        };
    }
};

/// What a client is told when it asks a node for its value. Doubles, because
/// that is what AT-SPI's `Value` interface is in.
pub const Value = struct {
    current: f64,
    min: f64,
    max: f64,
    /// The smallest change the value can take.
    increment: f64,
};

pub const Node = struct {
    id: NodeId,
    role: Role,
    /// Owned. For static text, the text itself.
    name: []u8,
    /// The layout element whose bounds are this node's.
    element: Index,
    state: State,
    /// The text a text field holds. Borrowed: the application owns it.
    doc: ?*const Document = null,
    /// Where a scroll bar's value is read from. Null for every other role.
    value: ?ValueSource = null,
    /// The node whose *name* labels this one, for AT-SPI's `labelled-by`.
    labelled_by: ?NodeId = null,
    /// What this node pops up *for*: the control it is anchored to, for
    /// AT-SPI's `popup-for`. Null for everything that is not a popup.
    popup_for: ?NodeId = null,
    parent: NodeId,
    children: std.ArrayList(NodeId) = .empty,
    alive: bool = true,
};

pub const Info = struct {
    role: Role,
    name: []const u8 = "",
    state: State = .{},
    doc: ?*const Document = null,
    value: ?ValueSource = null,
    labelled_by: ?NodeId = null,
    popup_for: ?NodeId = null,

    /// Where to hang this node, when that is **not** where layout puts it.
    ///
    /// Everything else in this tree gets its parent from the layout tree:
    /// the nearest ancestor element that already carries a node. That rule
    /// is what makes `register` order the tree's shape, and what makes the
    /// accessibility tree impossible to get quietly out of step with what is
    /// on screen -- there is no second structure to keep in sync, because
    /// there is no second structure.
    ///
    /// This is the one way out of it, and it exists for one reason. A popup
    /// is anchored to the control that opened it, so in layout it is a child
    /// of that control -- which is what makes it follow the control when the
    /// list under it scrolls. AT-SPI wants the opposite: a popup is a
    /// sibling near the top, with a `popup_for` relation back to the anchor.
    /// Both are right about different things, and only one of them can be the
    /// parent.
    ///
    /// Use it for popups and for nothing else. A node that sets this is a
    /// node whose place in the accessibility tree no longer follows from
    /// where it is drawn, and the cost of that is exactly the drift the rule
    /// above prevents.
    parent: ?NodeId = null,
};

pub const Tree = struct {
    gpa: Allocator,
    /// Indexed by id. Removed nodes keep their slot, marked dead.
    nodes: std.ArrayList(Node) = .empty,
    /// Which node a layout element carries, for finding parents.
    by_element: std.AutoHashMapUnmanaged(Index, NodeId) = .empty,
    focus: NodeId = no_node,
    /// Bumped whenever a node is added or removed, so that an adapter can
    /// tell whether a cached list of children is still the list.
    revision: u64 = 1,

    pub const root: NodeId = 0;

    /// A tree with its root, carried by the layout root.
    pub fn init(gpa: Allocator, name: []const u8) Allocator.Error!Tree {
        var t: Tree = .{ .gpa = gpa };
        errdefer t.deinit();
        try t.nodes.append(gpa, .{
            .id = root,
            .role = .window,
            .name = try gpa.dupe(u8, name),
            .element = 0,
            .state = .{},
            .parent = no_node,
        });
        try t.by_element.put(gpa, 0, root);
        return t;
    }

    pub fn deinit(self: *Tree) void {
        for (self.nodes.items) |*n| {
            self.gpa.free(n.name);
            n.children.deinit(self.gpa);
        }
        self.nodes.deinit(self.gpa);
        self.by_element.deinit(self.gpa);
        self.* = undefined;
    }

    /// Registers layout element `el` as an accessible node, as the last child
    /// of the node carried by its nearest registered layout ancestor.
    ///
    /// Register parents before children, which is the order a builder creates
    /// them in anyway.
    pub fn add(self: *Tree, layout: *const LayoutTree, el: Index, info: Info) Allocator.Error!NodeId {
        std.debug.assert(!self.by_element.contains(el));
        var owner: NodeId = root;
        if (info.parent) |explicit| {
            // See `Info.parent`: the escape hatch, for a popup and nothing
            // else. Asserted alive rather than trusted, because a stale id
            // here would silently reparent a subtree.
            std.debug.assert(self.get(explicit) != null);
            owner = explicit;
        } else {
            var up = layout.parentOf(el);
            while (up != tree_mod.none) : (up = layout.parentOf(up)) {
                if (self.by_element.get(up)) |p| {
                    owner = p;
                    break;
                }
            }
        }
        const id: NodeId = @intCast(self.nodes.items.len);
        const name = try self.gpa.dupe(u8, info.name);
        errdefer self.gpa.free(name);
        try self.nodes.append(self.gpa, .{
            .id = id,
            .role = info.role,
            .name = name,
            .element = el,
            .state = info.state,
            .doc = info.doc,
            .value = info.value,
            .labelled_by = info.labelled_by,
            .popup_for = info.popup_for,
            .parent = owner,
        });
        errdefer _ = self.nodes.pop();
        try self.nodes.items[owner].children.append(self.gpa, id);
        try self.by_element.put(self.gpa, el, id);
        self.revision += 1;
        return id;
    }

    /// Removes a node and everything under it. Their ids stay retired.
    pub fn remove(self: *Tree, id: NodeId) void {
        std.debug.assert(id != root);
        const n = self.get(id) orelse return;
        const siblings = &self.nodes.items[n.parent].children;
        if (std.mem.indexOfScalar(NodeId, siblings.items, id)) |i| _ = siblings.orderedRemove(i);
        self.kill(id);
        self.revision += 1;
    }

    fn kill(self: *Tree, id: NodeId) void {
        const n = &self.nodes.items[id];
        for (n.children.items) |c| self.kill(c);
        n.alive = false;
        _ = self.by_element.remove(n.element);
        if (self.focus == id) self.focus = no_node;
    }

    /// The node, or null when the id was never issued or has been removed.
    pub fn get(self: *const Tree, id: NodeId) ?*const Node {
        if (id >= self.nodes.items.len) return null;
        const n = &self.nodes.items[id];
        return if (n.alive) n else null;
    }

    pub fn nodeFor(self: *const Tree, el: Index) ?NodeId {
        return self.by_element.get(el);
    }

    /// The node layout element `el` belongs to: its own, or that of its
    /// nearest registered layout ancestor, and the root when nothing above
    /// it is registered.
    ///
    /// The question a hit test asks once it knows which box is under a
    /// point. Which box is the scene's answer (`Scene.hitTest`), not this
    /// tree's. Walking down from the root through nodes whose bounds hold
    /// the point gets a popover wrong two ways: registered under the row
    /// that owns it, it is outside that row's bounds and never reached;
    /// registered as a later sibling (`Info.parent`), it is found only by a
    /// walk that prefers the last child holding the point. And neither walk
    /// knows about layers, which decide what is painted on top.
    pub fn nodeAbove(self: *const Tree, layout: *const LayoutTree, el: Index) NodeId {
        var at = el;
        while (at != tree_mod.none) : (at = layout.parentOf(at)) {
            if (self.by_element.get(at)) |n| {
                if (self.get(n) != null) return n;
            }
        }
        return root;
    }

    /// The child of `ancestor` on the way down to `n`: what a protocol that
    /// answers one level at a time (AT-SPI's `GetAccessibleAtPoint`) returns
    /// when `n` is what is under the point. Null when `n` is `ancestor`
    /// itself or not below it.
    pub fn childToward(self: *const Tree, ancestor: NodeId, n: NodeId) ?NodeId {
        var at = n;
        while (self.parent(at)) |up| : (at = up) {
            if (up == ancestor) return at;
        }
        return null;
    }

    pub fn children(self: *const Tree, id: NodeId) []const NodeId {
        const n = self.get(id) orelse return &.{};
        return n.children.items;
    }

    pub fn parent(self: *const Tree, id: NodeId) ?NodeId {
        const n = self.get(id) orelse return null;
        return if (n.parent == no_node) null else n.parent;
    }

    pub fn indexInParent(self: *const Tree, id: NodeId) ?usize {
        const p = self.parent(id) orelse return null;
        return std.mem.indexOfScalar(NodeId, self.nodes.items[p].children.items, id);
    }

    /// In layout units, from the top-left of the window's content: where the
    /// layout put the node's element this frame.
    pub fn bounds(self: *const Tree, id: NodeId, layout: *const LayoutTree) ?Rect {
        const n = self.get(id) orelse return null;
        return layout.bounds(n.element);
    }

    /// A node's value, read out of layout on every call. Null for a node
    /// that has none, which is every role but `scroll_bar`.
    ///
    /// `min` is zero, and not only because a scroll offset starts there: Orca
    /// computes a percentage as `value / (max - min)` and never subtracts the
    /// minimum, so a value interface with a non-zero minimum is one a screen
    /// reader reads wrong. Measured in `ax_value.py`, and written up in the
    /// README; a slider that needs a real minimum will have to deal with it.
    ///
    /// `increment` is one layout unit. The scroll offset is a float and the
    /// bar's own arithmetic has no quantum, so there is no smaller change
    /// that means anything; how far a wheel notch or an arrow key scrolls is
    /// the application's business and not the bar's, which is why it is not
    /// this.
    pub fn valueOf(self: *const Tree, id: NodeId, layout: *const LayoutTree) ?Value {
        const n = self.get(id) orelse return null;
        const src = n.value orelse return null;
        const range = layout.scrollRange(src.element());
        const style = layout.style(src.element());
        return switch (src) {
            .scroll_y => .{ .current = style.scroll_y, .min = 0, .max = range.h, .increment = 1 },
            .scroll_x => .{ .current = style.scroll_x, .min = 0, .max = range.w, .increment = 1 },
        };
    }

    pub fn setName(self: *Tree, id: NodeId, name: []const u8) Allocator.Error!void {
        if (self.get(id) == null) return;
        const n = &self.nodes.items[id];
        const copy = try self.gpa.dupe(u8, name);
        self.gpa.free(n.name);
        n.name = copy;
    }

    /// Replaces a node's state and returns **the state it had**.
    ///
    /// The old value and not a mask of what moved, because the adapter needs
    /// more than the difference of these bits. What a listener was told is a
    /// `StateSet`, which `a11y.statesOf` derives from the role as well --
    /// a button is `focusable` to AT-SPI whatever this flag says -- so the
    /// signals to send are the difference of the set *before* and the set
    /// *after*, and the set before needs the state before.
    /// `a11y.statesWere` takes this value and gives that set.
    ///
    /// An unchanged state and a node that is gone both come back as the state
    /// that is already there, so a caller may hand the result straight to its
    /// adapter: the difference is empty and nothing is sent.
    ///
    /// Focus is dropped if the node can no longer hold it, because "only a
    /// focusable node can hold focus" is this tree's own invariant and
    /// `setFocus` already enforces the other direction. Where focus should go
    /// *instead* is policy -- GTK moves it on, a dialog may not -- so that is
    /// the caller's, and a caller that moves it will tell its adapter anyway.
    pub fn setState(self: *Tree, id: NodeId, s: State) State {
        if (self.get(id) == null) return s;
        const n = &self.nodes.items[id];
        const old = n.state;
        n.state = s;
        if (self.focus == id and (!s.focusable or s.disabled)) self.focus = no_node;
        return old;
    }

    pub fn setDocument(self: *Tree, id: NodeId, doc: ?*const Document) void {
        if (self.get(id) == null) return;
        self.nodes.items[id].doc = doc;
    }

    /// The focused node, or `no_node`. Only a focusable node can hold focus.
    pub fn setFocus(self: *Tree, id: NodeId) void {
        if (id == no_node) {
            self.focus = no_node;
            return;
        }
        const n = self.get(id) orelse return;
        if (n.state.focusable) self.focus = id;
    }

    /// How many ids have been handed out, live or not. The bound for a walk
    /// in registration order, which is what `focus.next` is: a dead node's
    /// slot is kept, so the ids of the ones around it do not move.
    pub fn len(self: *const Tree) usize {
        return self.nodes.items.len;
    }

    /// Live nodes, counted. The bulk question AT-SPI's `Cache.GetItems` asks.
    pub fn count(self: *const Tree) usize {
        var c: usize = 0;
        for (self.nodes.items) |n| c += @intFromBool(n.alive);
        return c;
    }
};

// ---------------------------------------------------------------------- tests

const testing = std.testing;

test "a node's parent is its nearest registered layout ancestor" {
    var lt = try LayoutTree.init(testing.allocator);
    defer lt.deinit();
    const card = try lt.appendChild(lt.root(), .{});
    // Two layers of layout that are not things: a row and a spacer column.
    const row = try lt.appendChild(card, .{});
    const col = try lt.appendChild(row, .{});
    const label = try lt.appendChild(col, .{});

    var at = try Tree.init(testing.allocator, "demo");
    defer at.deinit();
    const c = try at.add(&lt, card, .{ .role = .group, .name = "card" });
    const l = try at.add(&lt, label, .{ .role = .static_text, .name = "tiếng Việt" });

    try testing.expectEqual(@as(?NodeId, c), at.parent(l));
    try testing.expectEqual(@as(?NodeId, Tree.root), at.parent(c));
    try testing.expectEqualSlices(NodeId, &.{c}, at.children(Tree.root));
    try testing.expectEqualSlices(NodeId, &.{l}, at.children(c));
    try testing.expectEqual(@as(?usize, 0), at.indexInParent(l));
    // The layout elements in between are not in the tree at all.
    try testing.expectEqual(@as(?NodeId, null), at.nodeFor(row));
    try testing.expectEqual(@as(usize, 3), at.count());
}

test "the node under a point is the painted box's, found through the scene" {
    // A sidebar row owns a popover that sits out of flow over the main
    // pane, on the popover layer; the popover holds a button. Under the
    // button's centre the main pane's label is in layout too. Walking down
    // from the root through bounds that hold the point finds the label,
    // because the row that owns the popover does not hold it. What is on
    // screen there is the button, and the scene says so.
    const Scene = @import("scene.zig").Scene;
    var lt = try LayoutTree.init(testing.allocator);
    defer lt.deinit();
    try lt.setStyle(lt.root(), .{ .axis = .row, .padding = 0 });
    const side = try lt.appendChild(lt.root(), .{ .axis = .col, .width = .{ .fixed = 100 } });
    const row = try lt.appendChild(side, .{ .height = .{ .fixed = 20 } });
    const pop = try lt.appendChild(row, .{
        .position = .absolute,
        .left = 150,
        .top = 0,
        .width = .{ .fixed = 120 },
        .height = .{ .fixed = 60 },
        .padding = 10,
    });
    lt.setPaint(pop, .{ .layer = @import("paint.zig").layers.popover });
    const button = try lt.appendChild(pop, .{ .width = .{ .fixed = 60 }, .height = .{ .fixed = 20 } });
    const main = try lt.appendChild(lt.root(), .{ .width = .{ .grow = 1 } });
    const label = try lt.appendChild(main, .{ .width = .{ .fixed = 300 }, .height = .{ .fixed = 200 } });
    lt.layout(.{ .w = 400, .h = 300 });

    var at = try Tree.init(testing.allocator, "demo");
    defer at.deinit();
    const r = try at.add(&lt, row, .{ .role = .list_item, .name = "Tài liệu" });
    const b = try at.add(&lt, button, .{ .role = .button, .name = "Đồng ý" });
    const l = try at.add(&lt, label, .{ .role = .static_text, .name = "nội dung" });
    try testing.expectEqual(@as(?NodeId, r), at.parent(b));

    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    _ = try scene.build(&lt);

    const bb = lt.bounds(button);
    const p: geometry.Point = .{ .x = bb.x + bb.w / 2, .y = bb.y + bb.h / 2 };
    // The label is under the point in layout, and the row is not.
    try testing.expect(lt.bounds(label).contains(p));
    try testing.expect(!lt.bounds(row).contains(p));

    const hit = scene.hitTest(p) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(b, at.nodeAbove(&lt, hit));
    // A box with no node of its own belongs to its nearest registered
    // ancestor: the popover's padding is the row's, and the main pane's
    // own box, which nothing registered, is the root's.
    try testing.expectEqual(r, at.nodeAbove(&lt, pop));
    try testing.expectEqual(Tree.root, at.nodeAbove(&lt, main));
    try testing.expectEqual(l, at.nodeAbove(&lt, label));
    // One level at a time, as AT-SPI asks: the root's child toward the
    // button is the row, the row's is the button, and the button has none.
    try testing.expectEqual(@as(?NodeId, r), at.childToward(Tree.root, b));
    try testing.expectEqual(@as(?NodeId, b), at.childToward(r, b));
    try testing.expectEqual(@as(?NodeId, null), at.childToward(b, b));
    // The label is not on the way to the button.
    try testing.expectEqual(@as(?NodeId, null), at.childToward(l, b));
    // A removed node does not answer.
    at.remove(b);
    try testing.expectEqual(r, at.nodeAbove(&lt, button));
}

test "ids are never reused, and a removed id answers null" {
    var lt = try LayoutTree.init(testing.allocator);
    defer lt.deinit();
    const a = try lt.appendChild(lt.root(), .{});
    const a1 = try lt.appendChild(a, .{});
    const b = try lt.appendChild(lt.root(), .{});

    var at = try Tree.init(testing.allocator, "demo");
    defer at.deinit();
    const na = try at.add(&lt, a, .{ .role = .group, .name = "a" });
    const na1 = try at.add(&lt, a1, .{ .role = .button, .name = "ok", .state = .{ .focusable = true } });
    at.setFocus(na1);
    const rev = at.revision;

    at.remove(na);
    try testing.expect(at.revision > rev);
    try testing.expectEqual(@as(?*const Node, null), at.get(na));
    // The subtree went with it, focus included.
    try testing.expectEqual(@as(?*const Node, null), at.get(na1));
    try testing.expectEqual(no_node, at.focus);
    try testing.expectEqual(@as(usize, 0), at.children(Tree.root).len);

    // A new node does not inherit a retired id, so an adapter still holding
    // `na1` cannot end up describing it.
    const nb = try at.add(&lt, b, .{ .role = .static_text, .name = "b" });
    try testing.expect(nb != na and nb != na1);
    try testing.expectEqual(@as(?*const Node, null), at.get(na1));
}

test "bounds are read from layout, so a relayout is never stale" {
    var lt = try LayoutTree.init(testing.allocator);
    defer lt.deinit();
    const box = try lt.appendChild(lt.root(), .{ .width = .{ .fixed = 40 }, .height = .{ .fixed = 10 }, .padding = 0 });
    try lt.setStyle(lt.root(), .{ .padding = 5 });
    lt.layout(.{ .w = 200, .h = 100 });

    var at = try Tree.init(testing.allocator, "demo");
    defer at.deinit();
    const n = try at.add(&lt, box, .{ .role = .static_text, .name = "x" });
    try testing.expectEqual(@as(f32, 5), at.bounds(n, &lt).?.x);

    try lt.setStyle(lt.root(), .{ .padding = 9 });
    _ = lt.flush();
    try testing.expectEqual(@as(f32, 9), at.bounds(n, &lt).?.x);
}

test "only a focusable node takes focus" {
    var lt = try LayoutTree.init(testing.allocator);
    defer lt.deinit();
    const a = try lt.appendChild(lt.root(), .{});
    const b = try lt.appendChild(lt.root(), .{});
    var at = try Tree.init(testing.allocator, "demo");
    defer at.deinit();
    const text = try at.add(&lt, a, .{ .role = .static_text, .name = "label" });
    const field = try at.add(&lt, b, .{ .role = .text_field, .state = .{ .focusable = true, .editable = true } });
    at.setFocus(text);
    try testing.expectEqual(no_node, at.focus);
    at.setFocus(field);
    try testing.expectEqual(field, at.focus);
}

test "setState reports which bits moved, and drops focus it cannot keep" {
    var lt = try LayoutTree.init(std.testing.allocator);
    defer lt.deinit();
    var at = try Tree.init(std.testing.allocator, "w");
    defer at.deinit();
    const el = try lt.appendChild(lt.root(), .{});
    const b = try at.add(&lt, el, .{
        .role = .button,
        .name = "OK",
        .state = .{ .focusable = true },
    });
    at.setFocus(b);
    try std.testing.expectEqual(b, at.focus);

    // Disabling it gives back the state it had, which is what an adapter
    // needs to work out what a listener was told before.
    const was = at.setState(b, .{ .focusable = false, .disabled = true });
    try std.testing.expect(was.focusable and !was.disabled);
    // It cannot hold focus any more, so it does not.
    try std.testing.expectEqual(no_node, at.focus);
    try std.testing.expect(at.get(b).?.state.disabled);

    // Setting the same state again gives back that same state, so the
    // difference is empty and a signal goes to nobody.
    const again = at.setState(b, .{ .focusable = false, .disabled = true });
    try std.testing.expectEqual(
        @as(u8, @bitCast(@as(State, .{ .focusable = false, .disabled = true }))),
        @as(u8, @bitCast(again)),
    );

    // And a node that is gone is not an error: it reports the state asked
    // for, so the difference is empty there too.
    at.remove(b);
    const dead = at.setState(b, .{ .focusable = true });
    try std.testing.expect(dead.focusable);
}

test "a group is the same-role siblings, with the node itself among them" {
    var lt = try LayoutTree.init(testing.allocator);
    defer lt.deinit();
    const box = try lt.appendChild(lt.root(), .{});
    var els: [3]Index = undefined;
    for (&els) |*e| e.* = try lt.appendChild(box, .{});
    const ok_el = try lt.appendChild(box, .{});
    const cancel_el = try lt.appendChild(box, .{});

    var at = try Tree.init(testing.allocator, "demo");
    defer at.deinit();
    const panel = try at.add(&lt, box, .{ .role = .group, .name = "Sắp xếp" });
    var ids: [3]NodeId = undefined;
    for (&ids, els) |*id, e| id.* = try at.add(&lt, e, .{
        .role = .radio_button,
        .name = "choice",
        .state = .{ .focusable = true },
    });
    // Two buttons under the same parent, sharing a role: not a group. Without
    // `isOneOfAGroup` they would be one, and a screen reader would announce
    // "Đồng ý, 1 of 2".
    const ok = try at.add(&lt, ok_el, .{ .role = .button, .name = "Đồng ý" });
    const cancel = try at.add(&lt, cancel_el, .{ .role = .button, .name = "Huỷ" });

    for (ids) |id| {
        var it = groupMembers(&at, id);
        try testing.expectEqual(@as(usize, 3), it.count());
        // Tree order, and the node itself is in its own group: the AT-SPI
        // relation is specified that way and Orca reads the position out of
        // it by index. See `a11y.Relation.member_of`.
        try testing.expectEqual(@as(?NodeId, ids[0]), it.next());
        try testing.expectEqual(@as(?NodeId, ids[1]), it.next());
        try testing.expectEqual(@as(?NodeId, ids[2]), it.next());
        try testing.expectEqual(@as(?NodeId, null), it.next());
    }

    for ([_]NodeId{ ok, cancel, panel, Tree.root }) |id| {
        try testing.expectEqual(@as(usize, 0), groupMembers(&at, id).count());
    }
    // A dead id has no group either, rather than the group of whatever used
    // to be there.
    at.remove(ids[2]);
    try testing.expectEqual(@as(usize, 0), groupMembers(&at, ids[2]).count());
    try testing.expectEqual(@as(usize, 2), groupMembers(&at, ids[0]).count());
}

test "membership keeps a member navigation skips" {
    var lt = try LayoutTree.init(testing.allocator);
    defer lt.deinit();
    const box = try lt.appendChild(lt.root(), .{});
    var els: [3]Index = undefined;
    for (&els) |*e| e.* = try lt.appendChild(box, .{});

    var at = try Tree.init(testing.allocator, "demo");
    defer at.deinit();
    _ = try at.add(&lt, box, .{ .role = .group, .name = "Sắp xếp" });
    var ids: [3]NodeId = undefined;
    for (&ids, els) |*id, e| id.* = try at.add(&lt, e, .{
        .role = .radio_button,
        .name = "choice",
        .state = .{ .focusable = true },
    });

    // The middle choice greyed out. `focus.arrow` steps over it; the set does
    // not shrink, because the choice still exists and "2 of 3" would
    // otherwise become "2 of 2" the moment something was disabled.
    _ = at.setState(ids[1], .{ .focusable = true, .disabled = true });
    try testing.expectEqual(@as(usize, 3), groupMembers(&at, ids[0]).count());
    var it = groupMembers(&at, ids[1]);
    try testing.expectEqual(@as(usize, 3), it.count());
    try testing.expectEqual(@as(?NodeId, ids[0]), it.next());
    try testing.expectEqual(@as(?NodeId, ids[1]), it.next());
}

test "two groups under two parents do not mix" {
    var lt = try LayoutTree.init(testing.allocator);
    defer lt.deinit();
    const left = try lt.appendChild(lt.root(), .{});
    const right = try lt.appendChild(lt.root(), .{});
    const l1 = try lt.appendChild(left, .{});
    const l2 = try lt.appendChild(left, .{});
    const r1 = try lt.appendChild(right, .{});

    var at = try Tree.init(testing.allocator, "demo");
    defer at.deinit();
    _ = try at.add(&lt, left, .{ .role = .group, .name = "Sắp xếp" });
    _ = try at.add(&lt, right, .{ .role = .group, .name = "Hiện" });
    const a = try at.add(&lt, l1, .{ .role = .radio_button, .name = "a", .state = .{ .focusable = true } });
    const b = try at.add(&lt, l2, .{ .role = .radio_button, .name = "b", .state = .{ .focusable = true } });
    const c = try at.add(&lt, r1, .{ .role = .radio_button, .name = "c", .state = .{ .focusable = true } });

    try testing.expectEqual(@as(usize, 2), groupMembers(&at, a).count());
    try testing.expectEqual(@as(usize, 2), groupMembers(&at, b).count());
    // Alone in its box: a group of one, which `appendMemberOf` sends no
    // relation for -- "this is itself" is not a grouping.
    try testing.expectEqual(@as(usize, 1), groupMembers(&at, c).count());
}

test "a scroll bar's value is read out of layout, never stored" {
    var lt = try LayoutTree.init(testing.allocator);
    defer lt.deinit();
    const row = try lt.appendChild(lt.root(), .{ .axis = .row, .align_items = .stretch });
    const list = try lt.appendChild(row, .{
        .width = .{ .fixed = 200 },
        .height = .{ .fixed = 100 },
    });
    for (0..8) |_| _ = try lt.appendChild(list, .{
        .height = .{ .fixed = 50 },
        .flex_shrink = 0,
    });
    const bar_el = try lt.appendChild(row, .{ .width = .{ .fixed = 10 } });
    lt.layout(.{ .w = 400, .h = 200 });
    _ = lt.flush();

    var at = try Tree.init(testing.allocator, "demo");
    defer at.deinit();
    const bar = try at.add(&lt, bar_el, .{
        .role = .scroll_bar,
        .name = "Danh sách",
        .value = .{ .scroll_y = list },
    });

    // 400 of content in a 100-unit box: 300 to scroll, and nothing scrolled.
    const at_top = at.valueOf(bar, &lt).?;
    try testing.expectEqual(@as(f64, 0), at_top.current);
    try testing.expectEqual(@as(f64, 0), at_top.min);
    try testing.expectEqual(@as(f64, 300), at_top.max);
    // One layout unit. Not a wheel notch: how far a notch goes is the
    // application's, and a bar whose increment said otherwise would be
    // telling a screen reader something only the caller knows.
    try testing.expectEqual(@as(f64, 1), at_top.increment);

    // Scrolled with nothing told to the accessibility tree at all. This is
    // the whole point of borrowing the element instead of copying numbers:
    // there is no `setValue` to forget to call.
    _ = try lt.scrollBy(list, 0, 120);
    lt.layout(.{ .w = 400, .h = 200 });
    _ = lt.flush();
    try testing.expectEqual(@as(f64, 120), at.valueOf(bar, &lt).?.current);
    try testing.expectEqual(@as(f64, 300), at.valueOf(bar, &lt).?.max);

    // And a box grown until its content fits has nothing left to scroll, so
    // the maximum goes to zero rather than negative.
    var tall = lt.style(list);
    tall.height = .{ .fixed = 500 };
    try lt.setStyle(list, tall);
    lt.layout(.{ .w = 400, .h = 600 });
    _ = lt.flush();
    try testing.expectEqual(@as(f64, 0), at.valueOf(bar, &lt).?.max);
}

test "only a node with a value source has one" {
    var lt = try LayoutTree.init(testing.allocator);
    defer lt.deinit();
    const box = try lt.appendChild(lt.root(), .{ .width = .{ .fixed = 50 }, .height = .{ .fixed = 50 } });
    const other = try lt.appendChild(lt.root(), .{ .width = .{ .fixed = 50 }, .height = .{ .fixed = 50 } });
    lt.layout(.{ .w = 200, .h = 200 });
    _ = lt.flush();

    var at = try Tree.init(testing.allocator, "demo");
    defer at.deinit();
    const button = try at.add(&lt, box, .{ .role = .button, .name = "Đồng ý" });
    const bar = try at.add(&lt, other, .{ .role = .scroll_bar, .value = .{ .scroll_x = box } });

    // A role with no value source answers null, and so does the window: the
    // bridge turns that into *not advertising the interface*, and a client
    // that was told the interface was there and then got nothing would stop
    // trusting the tree.
    try testing.expectEqual(@as(?Value, null), at.valueOf(button, &lt));
    try testing.expectEqual(@as(?Value, null), at.valueOf(Tree.root, &lt));
    try testing.expect(at.valueOf(bar, &lt) != null);

    at.remove(bar);
    try testing.expectEqual(@as(?Value, null), at.valueOf(bar, &lt));
}
